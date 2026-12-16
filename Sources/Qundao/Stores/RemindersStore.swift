import AppKit
import Foundation
import Observation
import QundaoCore
import SwiftUI

struct ReminderRowDisplayInfo: Equatable, Sendable {
  let isOverdue: Bool
  let isToday: Bool
  let dueBadgeText: String?
  let notesPreview: String?
  let hasURL: Bool
  let isMailLink: Bool
  let isWeChatLink: Bool
  let isPulseLink: Bool
  let calendarTitle: String?
  let calendarColorHex: String
  let listColor: Color
}

private enum ReminderStoreFormatters {
  static let hhmm: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm"
    return f
  }()
}

/// 严格加锁的线程安全任务与观察者生命周期容器，支持在 nonisolated `deinit` 中零数据竞争清理。
private final class RemindersLifecycleBag: @unchecked Sendable {
  struct RefreshEntry {
    let id: UUID
    let includesCompleted: Bool
    let task: Task<Void, Never>
  }

  private let lock = NSLock()
  private let backend: RemindersBackendProtocol
  private var changeDebounceTask: Task<Void, Never>?
  private var toastDismissTask: Task<Void, Never>?
  private var activeRefresh: RefreshEntry?
  private var searchDebounceTask: Task<Void, Never>?
  private var dayChangeObserver: NSObjectProtocol?

  init(backend: RemindersBackendProtocol) {
    self.backend = backend
  }

  func setChangeDebounceTask(_ next: Task<Void, Never>?) {
    let old: Task<Void, Never>? = lock.withLock {
      let prev = changeDebounceTask
      changeDebounceTask = next
      return prev
    }
    old?.cancel()
  }

  func setToastDismissTask(_ next: Task<Void, Never>?) {
    let old: Task<Void, Never>? = lock.withLock {
      let prev = toastDismissTask
      toastDismissTask = next
      return prev
    }
    old?.cancel()
  }

  func setSearchDebounceTask(_ next: Task<Void, Never>?) {
    let old: Task<Void, Never>? = lock.withLock {
      let prev = searchDebounceTask
      searchDebounceTask = next
      return prev
    }
    old?.cancel()
  }

  func currentRefreshEntry() -> RefreshEntry? {
    lock.withLock { activeRefresh }
  }

  func setRefreshEntry(_ entry: RefreshEntry) {
    lock.withLock { activeRefresh = entry }
  }

  func clearRefreshEntryIfMatching(id: UUID) {
    lock.withLock {
      if activeRefresh?.id == id {
        activeRefresh = nil
      }
    }
  }

  func setDayChangeObserver(_ next: NSObjectProtocol?) {
    let old: NSObjectProtocol? = lock.withLock {
      let prev = dayChangeObserver
      dayChangeObserver = next
      return prev
    }
    if let old {
      NotificationCenter.default.removeObserver(old)
    }
  }

  func cancelAll() {
    lock.lock()
    let t1 = changeDebounceTask
    let t2 = toastDismissTask
    let t3 = activeRefresh?.task
    let t4 = searchDebounceTask
    let dayObs = dayChangeObserver
    changeDebounceTask = nil
    toastDismissTask = nil
    activeRefresh = nil
    searchDebounceTask = nil
    dayChangeObserver = nil
    lock.unlock()

    t1?.cancel()
    t2?.cancel()
    t3?.cancel()
    t4?.cancel()
    if let dayObs {
      NotificationCenter.default.removeObserver(dayObs)
    }
    backend.stopObservingChanges()
  }
}

@MainActor
@Observable
final class RemindersStore {
  // MARK: - UserDefaults Keys
  static let watchedCalendarsKey = "cn.kiliter.qundao.reminders.watchedCalendars"
  static let watchedInitializedKey = "cn.kiliter.qundao.reminders.watchedInitialized"
  static let showInCompactNotchKey = "cn.kiliter.qundao.reminders.showInCompactNotch"
  static let mailTargetCalendarKey = "cn.kiliter.qundao.reminders.mailTargetCalendar"
  static let wechatLinksKey = "cn.kiliter.qundao.reminders.wechatLinks"

  // MARK: - Dependencies
  let backend: RemindersBackendProtocol
  let urgentStore: UrgentMetadataStore
  let defaults: UserDefaults
  @ObservationIgnored private let lifecycle: RemindersLifecycleBag
  @ObservationIgnored let nowProvider: () -> Date
  @ObservationIgnored var urlOpener: ((URL) -> Void)?
  @ObservationIgnored var wechatDeepLinkHandler: ((String, String, String) -> Void)?
  @ObservationIgnored var pulseDeepLinkHandler: ((String) -> Void)?
  @ObservationIgnored var onWatchedRemindersChanged: (() -> Void)?
  @ObservationIgnored var onRemindersCatalogOrItemsChanged: (() -> Void)?

  @ObservationIgnored private var hasStartedObserving = false
  @ObservationIgnored private(set) var hasIncompleteLoadSucceeded = false
  @ObservationIgnored private(set) var hasFullLoadSucceeded = false
  @ObservationIgnored private var lastSuccessfulSyncAt: Date = .distantPast
  static let foregroundRefreshThrottleInterval: TimeInterval = 8.0
  @ObservationIgnored private var inFlightSelfWrites = 0
  @ObservationIgnored private var selfWriteSuppressUntil: Date = .distantPast
  @ObservationIgnored private var watchedInitialized: Bool
  @ObservationIgnored private var isReconcilingWatched = false
  @ObservationIgnored var explicitlyDeletedReminderKeys: Set<String> = []

  /// 每次提醒集合、外部 ID 索引或加载完成状态发生变化时递增，供邮件待办页轻量订阅双向对账。
  private(set) var reconciliationRevision: Int = 0

  // MARK: - Auth & Data
  var authState: RemindersAuthState
  var calendars: [ReminderCalendarItem] = [] {
    didSet {
      guard oldValue != calendars else { return }
      reconcileWatchedCalendarsWithLoadedList()
      guard !isBatchUpdating else { return }
      rebuildDerivedState()
    }
  }
  var reminders: [ReminderItem] = [] {
    didSet {
      guard oldValue != reminders else { return }
      recordRemovedReminderKeys(from: oldValue, to: reminders)
      guard !isBatchUpdating else { return }
      rebuildDerivedState()
    }
  }
  var isSyncing: Bool = false
  var lastSyncText: String = "EventKit 实时双向同步"
  var errorBanner: String?

  // MARK: - Multi-List 待(n) Attention Aggregation
  var watchedCalendarIDs: Set<String> {
    didSet {
      guard oldValue != watchedCalendarIDs else { return }
      defaults.set(watchedCalendarIDs.sorted(), forKey: Self.watchedCalendarsKey)
      if !isReconcilingWatched && !watchedInitialized {
        watchedInitialized = true
        defaults.set(true, forKey: Self.watchedInitializedKey)
      }
      if !isBatchUpdating {
        rebuildWatchedIncompleteReminders()
      }
    }
  }

  private(set) var watchedIncompleteReminders: [ReminderItem] = [] {
    didSet {
      if oldValue != watchedIncompleteReminders {
        onWatchedRemindersChanged?()
      }
    }
  }

  private(set) var watchedTodayReminders: [ReminderItem] = [] {
    didSet {
      if oldValue != watchedTodayReminders {
        onWatchedRemindersChanged?()
      }
    }
  }

  private(set) var watchedUpcomingReminders: [ReminderItem] = []
  private(set) var watchedOverdueCount: Int = 0

  var watchedTodayCount: Int {
    watchedTodayReminders.count
  }

  var watchedIncompleteCount: Int {
    watchedIncompleteReminders.count
  }

  var hasLoadedRemindersAtLeastOnce: Bool {
    hasIncompleteLoadSucceeded || hasFullLoadSucceeded
  }

  var showTodoInCompactNotch: Bool {
    didSet {
      guard oldValue != showTodoInCompactNotch else { return }
      defaults.set(showTodoInCompactNotch, forKey: Self.showInCompactNotchKey)
      onWatchedRemindersChanged?()
    }
  }

  // MARK: - Mail-to-Reminder Bridge Preferences
  var preferredMailTargetCalendarID: String? {
    didSet {
      let normalized = preferredMailTargetCalendarID?.trimmingCharacters(in: .whitespacesAndNewlines)
      let cleanValue = (normalized?.isEmpty == false) ? normalized : nil
      if preferredMailTargetCalendarID != cleanValue {
        preferredMailTargetCalendarID = cleanValue
        return
      }
      guard oldValue != preferredMailTargetCalendarID else { return }
      if let cleanValue {
        defaults.set(cleanValue, forKey: Self.mailTargetCalendarKey)
        // 在智能视图下修改默认写入列表时，同步更新快速新建栏的默认目标列表。
        if case .smart = selection,
           (cachedCalendarById[cleanValue]?.allowsModifications == true
             || writableCalendars.contains(where: { $0.id == cleanValue }))
        {
          quickCalendarId = cleanValue
        }
      } else {
        defaults.removeObject(forKey: Self.mailTargetCalendarKey)
      }
    }
  }

  // MARK: - WeChat Memo Linkage & Re-entrancy State
  var wechatReminderIDByRecordID: [String: String] = [:] {
    didSet {
      guard oldValue != wechatReminderIDByRecordID else { return }
      defaults.set(wechatReminderIDByRecordID, forKey: Self.wechatLinksKey)
    }
  }
  var inFlightWeChatRecordIDs: Set<String> = []
  @ObservationIgnored var wechatCreationWaiters: [String: [CheckedContinuation<ReminderItem, Error>]] = [:]

  // MARK: - Navigation & Filters
  var selection: ReminderSidebarSelection = .smart(.today) {
    didSet {
      guard oldValue != selection else { return }
      if !isBatchUpdating {
        rebuildFilteredBucketsOnly()
      }
      if case .smart(.completed) = selection,
         !hasFullLoadSucceeded,
         authState.isAuthorized {
        Task { [weak self] in
          await self?.ensureFullLoadedIfAuthorized()
        }
      }
    }
  }
  var selectedReminderId: String?
  var filterPriority: ReminderPriority? {
    didSet {
      guard !isBatchUpdating, oldValue != filterPriority else { return }
      rebuildFilteredBucketsOnly()
    }
  }
  var showCompletedInList: Bool = true {
    didSet {
      guard oldValue != showCompletedInList else { return }
      if !isBatchUpdating {
        rebuildFilteredBucketsOnly()
      }
      if !oldValue && showCompletedInList && hasIncompleteLoadSucceeded && !hasFullLoadSucceeded && authState.isAuthorized {
        Task { [weak self] in
          await self?.ensureFullLoadedIfAuthorized()
        }
      }
    }
  }
  var completedSectionCollapsed: Bool = true
  var sortOrder: ReminderSortOrder = .remindTime {
    didSet {
      guard !isBatchUpdating, oldValue != sortOrder else { return }
      rebuildFilteredBucketsOnly()
    }
  }
  var searchQuery: String = "" {
    didSet {
      guard oldValue != searchQuery else { return }
      lifecycle.setSearchDebounceTask(nil)
      if !isBatchUpdating {
        rebuildFilteredBucketsOnly()
      }
    }
  }
  var sidebarCollapsed: Bool = false
  var inspectorOpen: Bool = true

  // MARK: - Derived Caches
  @ObservationIgnored private var isBatchUpdating = false
  @ObservationIgnored private var lastDerivedNow: Date = .distantPast
  @ObservationIgnored private var cachedReminderIndexById: [String: Int] = [:]
  @ObservationIgnored private var cachedFilteredIdSet: Set<String> = []
  @ObservationIgnored private var hasFetchedAvailableSources = false
  @ObservationIgnored var cachedReminderByExternalId: [String: ReminderItem] = [:]
  @ObservationIgnored var cachedMailReminderByMessageID: [String: ReminderItem] = [:]
  @ObservationIgnored var cachedPulseReminderByAlertID: [String: ReminderItem] = [:]
  private var cachedAvailableSources: [ReminderSourceInfo] = []
  private var cachedWritableCalendars: [ReminderCalendarItem] = []
  private var cachedCalendarById: [String: ReminderCalendarItem] = [:]
  var cachedReminderById: [String: ReminderItem] = [:]
  private var cachedRowDisplayById: [String: ReminderRowDisplayInfo] = [:]
  private var cachedGroupedCalendars: [(sourceTitle: String, calendars: [ReminderCalendarItem])] = []
  private var cachedSmartCounts: [ReminderSmartView: Int] = [:]
  private var cachedCalendarIncompleteCounts: [String: Int] = [:]
  private var cachedFilteredReminders: [ReminderItem] = []
  private var cachedOverdueReminders: [ReminderItem] = []
  private var cachedPendingReminders: [ReminderItem] = []
  private var cachedCompletedReminders: [ReminderItem] = []

  // MARK: - Quick Capture Bar Draft
  var quickTitle: String = ""
  var quickDueDate: Date?
  var quickHasTime: Bool = false
  var quickTimeHour: Int = 9
  var quickTimeMinute: Int = 0
  var quickPriority: ReminderPriority = .none
  var quickCalendarId: String?
  var quickIsUrgent: Bool = false

  // MARK: - UI Signals & Modals
  var hudToast: ReminderHudToast?
  var showNewListSheet: Bool = false
  var editingCalendar: ReminderCalendarItem?
  var focusQuickInputTrigger: Int = 0
  var focusSearchTrigger: Int = 0

  // MARK: - Undo
  enum UndoAction {
    case restoreItem(ReminderItem)
    case deleteCreated(id: String)
  }
  private static let maxUndoDepth = 50
  private var undoStack: [UndoAction] = []
  var canUndo: Bool { !undoStack.isEmpty }

  init(
    backend: RemindersBackendProtocol? = nil,
    urgentStore: UrgentMetadataStore? = nil,
    defaults: UserDefaults = .standard,
    urlOpener: ((URL) -> Void)? = nil,
    wechatDeepLinkHandler: ((String, String, String) -> Void)? = nil,
    pulseDeepLinkHandler: ((String) -> Void)? = nil,
    nowProvider: @escaping () -> Date = { Date() }
  ) {
    self.defaults = defaults
    self.nowProvider = nowProvider
    self.urlOpener = urlOpener
    self.wechatDeepLinkHandler = wechatDeepLinkHandler
    self.pulseDeepLinkHandler = pulseDeepLinkHandler
    let resolvedUrgent = urgentStore ?? UrgentMetadataStore(defaults: defaults)
    self.urgentStore = resolvedUrgent
    let resolvedBackend = backend ?? EventKitRemindersBackend(urgentStore: resolvedUrgent)
    self.backend = resolvedBackend
    self.lifecycle = RemindersLifecycleBag(backend: resolvedBackend)
    self.authState = resolvedBackend.authorizationStatus()
    self.quickDueDate = ReminderItem.gregorianCalendar.startOfDay(for: nowProvider())

    let storedWatched = defaults.stringArray(forKey: Self.watchedCalendarsKey) ?? []
    self.watchedCalendarIDs = Set(storedWatched)
    self.watchedInitialized = defaults.bool(forKey: Self.watchedInitializedKey)
    if let storedCompact = defaults.object(forKey: Self.showInCompactNotchKey) as? Bool {
      self.showTodoInCompactNotch = storedCompact
    } else {
      self.showTodoInCompactNotch = true
    }
    let storedMailCal = defaults.string(forKey: Self.mailTargetCalendarKey)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
    self.preferredMailTargetCalendarID = (storedMailCal?.isEmpty == false) ? storedMailCal : nil
    if let rawLinks = defaults.dictionary(forKey: Self.wechatLinksKey) as? [String: String] {
      self.wechatReminderIDByRecordID = rawLinks
    }

    installDayChangeObserver()
  }

  deinit {
    lifecycle.cancelAll()
  }

  private func installDayChangeObserver() {
    let token = NotificationCenter.default.addObserver(
      forName: .NSCalendarDayChanged,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor [weak self] in
        guard let self, self.hasLoadedRemindersAtLeastOnce else { return }
        self.rebuildDerivedState()
      }
    }
    lifecycle.setDayChangeObserver(token)
  }

  // MARK: - Multi-List 待(n) API

  func isCalendarWatched(_ calendarID: String) -> Bool {
    watchedCalendarIDs.contains(calendarID)
  }

  func toggleWatchedCalendar(_ calendarID: String) {
    if watchedCalendarIDs.contains(calendarID) {
      watchedCalendarIDs.remove(calendarID)
    } else {
      watchedCalendarIDs.insert(calendarID)
    }
  }

  private func reconcileWatchedCalendarsWithLoadedList() {
    let validIDs = Set(calendars.map(\.id))

    if !watchedInitialized {
      guard !calendars.isEmpty else { return }
      let writable = calendars.filter(\.allowsModifications)
      let pool = writable.isEmpty ? calendars : writable

      var ordered: [ReminderCalendarItem] = []
      for cal in pool where cal.title == "邮件待办" {
        ordered.append(cal)
      }
      for cal in pool where cal.title != "邮件待办" {
        ordered.append(cal)
      }

      var autoSelected = Set(ordered.filter { $0.title == "邮件待办" }.map(\.id))
      for cal in ordered {
        if autoSelected.count >= 3 { break }
        autoSelected.insert(cal.id)
      }

      watchedInitialized = true
      defaults.set(true, forKey: Self.watchedInitializedKey)
      isReconcilingWatched = true
      watchedCalendarIDs = autoSelected
      isReconcilingWatched = false
    } else if !calendars.isEmpty || hasIncompleteLoadSucceeded {
      let pruned = watchedCalendarIDs.intersection(validIDs)
      if pruned != watchedCalendarIDs {
        isReconcilingWatched = true
        watchedCalendarIDs = pruned
        isReconcilingWatched = false
      }
    }

    if !calendars.isEmpty,
       let pref = preferredMailTargetCalendarID,
       !validIDs.contains(pref) {
      preferredMailTargetCalendarID = nil
    }
  }

  // MARK: - Computed Properties (O(1) Cache Reads)

  var writableCalendars: [ReminderCalendarItem] {
    if !cachedWritableCalendars.isEmpty || calendars.isEmpty {
      return cachedWritableCalendars
    }
    return calendars.filter(\.allowsModifications)
  }

  var todayBadgeCount: Int {
    cachedSmartCounts[.today] ?? 0
  }

  var smartCounts: [ReminderSmartView: Int] {
    cachedSmartCounts
  }

  func smartCount(for view: ReminderSmartView, now: Date? = nil) -> Int {
    let refNow = now ?? nowProvider()
    if abs(refNow.timeIntervalSince(lastDerivedNow)) < 2.0 {
      return cachedSmartCounts[view] ?? 0
    }
    let boundaries = ReminderDateBoundaries(now: refNow)
    return reminders.reduce(into: 0) { count, item in
      if matchesSmartView(item, view: view, boundaries: boundaries, displayInfo: nil) {
        count += 1
      }
    }
  }

  func incompleteCount(inCalendar calendarId: String) -> Int {
    cachedCalendarIncompleteCounts[calendarId] ?? 0
  }

  var groupedCalendars: [(sourceTitle: String, calendars: [ReminderCalendarItem])] {
    cachedGroupedCalendars
  }

  var availableSources: [ReminderSourceInfo] {
    if hasFetchedAvailableSources || !cachedAvailableSources.isEmpty {
      return cachedAvailableSources
    }
    return backend.availableSources()
  }

  var currentHeaderTitle: String {
    switch selection {
    case .smart(let view):
      return view.headerTitle
    case .list(let calId):
      return cachedCalendarById[calId]?.title ?? "提醒列表"
    }
  }

  var currentHeaderColorHex: String {
    switch selection {
    case .smart(let view):
      return view.accentHex
    case .list(let calId):
      return cachedCalendarById[calId]?.colorHex ?? "#E60012"
    }
  }

  var isSmartViewActive: Bool {
    if case .smart = selection { return true }
    return false
  }

  var filteredReminders: [ReminderItem] {
    cachedFilteredReminders
  }

  var overdueReminders: [ReminderItem] {
    cachedOverdueReminders
  }

  var pendingReminders: [ReminderItem] {
    cachedPendingReminders
  }

  var completedReminders: [ReminderItem] {
    cachedCompletedReminders
  }

  var selectedReminder: ReminderItem? {
    guard let selectedReminderId else { return nil }
    return cachedReminderById[selectedReminderId]
  }

  func reminder(for id: String) -> ReminderItem? {
    cachedReminderById[id]
  }

  func calendar(for calendarId: String) -> ReminderCalendarItem? {
    cachedCalendarById[calendarId]
  }

  func rowDisplayInfo(for reminderId: String) -> ReminderRowDisplayInfo? {
    cachedRowDisplayById[reminderId]
  }

  // MARK: - Debounced Search

  func updateSearchQueryDebounced(_ query: String) {
    if query.isEmpty {
      lifecycle.setSearchDebounceTask(nil)
      if searchQuery != "" {
        searchQuery = ""
      }
      return
    }
    let task = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 120_000_000)
      guard !Task.isCancelled, let self else { return }
      if self.searchQuery != query {
        self.searchQuery = query
      }
    }
    lifecycle.setSearchDebounceTask(task)
  }

  func setSearchQueryImmediately(_ query: String) {
    lifecycle.setSearchDebounceTask(nil)
    if searchQuery != query {
      searchQuery = query
    }
  }

  // MARK: - Batch & Incremental State Builders

  func performBatchUpdate(_ updates: () -> Void) {
    let wasBatching = isBatchUpdating
    isBatchUpdating = true
    defer {
      isBatchUpdating = wasBatching
      if !wasBatching {
        rebuildDerivedState()
      }
    }
    updates()
  }

  private func recordRemovedReminderKeys(from oldList: [ReminderItem], to newList: [ReminderItem]) {
    var newIDs = Set<String>()
    newIDs.reserveCapacity(newList.count)
    for item in newList {
      newIDs.insert(item.id)
      explicitlyDeletedReminderKeys.remove(item.id)
      if let ext = item.externalId, !ext.isEmpty {
        explicitlyDeletedReminderKeys.remove(ext)
      }
    }

    var removedIDs = Set<String>()
    for oldItem in oldList where !newIDs.contains(oldItem.id) {
      removedIDs.insert(oldItem.id)
      explicitlyDeletedReminderKeys.insert(oldItem.id)
      if let ext = oldItem.externalId, !ext.isEmpty {
        explicitlyDeletedReminderKeys.insert(ext)
      }
    }
    if !removedIDs.isEmpty {
      pruneWeChatLinks(deletedReminderIDs: removedIDs)
    }
  }

  private func rebuildDerivedState() {
    let now = nowProvider()
    let cal = ReminderItem.gregorianCalendar
    let boundaries = ReminderDateBoundaries(now: now, calendar: cal)
    lastDerivedNow = now

    var calMap: [String: ReminderCalendarItem] = [:]
    calMap.reserveCapacity(calendars.count)
    var writableList: [ReminderCalendarItem] = []
    writableList.reserveCapacity(calendars.count)
    var order: [String] = []
    var grouped: [String: [ReminderCalendarItem]] = [:]
    for calendarItem in calendars {
      calMap[calendarItem.id] = calendarItem
      if calendarItem.allowsModifications {
        writableList.append(calendarItem)
      }
      if grouped[calendarItem.sourceTitle] == nil {
        order.append(calendarItem.sourceTitle)
        grouped[calendarItem.sourceTitle] = []
      }
      grouped[calendarItem.sourceTitle]?.append(calendarItem)
    }
    let nextGrouped = order.map { ($0, grouped[$0] ?? []) }
    if cachedCalendarById != calMap {
      cachedCalendarById = calMap
    }
    if cachedWritableCalendars != writableList {
      cachedWritableCalendars = writableList
    }
    if !groupedCalendarsEqual(cachedGroupedCalendars, nextGrouped) {
      cachedGroupedCalendars = nextGrouped
    }

    var remMap: [String: ReminderItem] = [:]
    remMap.reserveCapacity(reminders.count)
    var extMap: [String: ReminderItem] = [:]
    extMap.reserveCapacity(reminders.count)
    var mailMsgMap: [String: ReminderItem] = [:]
    var pulseAlertMap: [String: ReminderItem] = [:]
    var indexMap: [String: Int] = [:]
    indexMap.reserveCapacity(reminders.count)
    var displayMap: [String: ReminderRowDisplayInfo] = [:]
    displayMap.reserveCapacity(reminders.count)

    var sCounts: [ReminderSmartView: Int] = [
      .today: 0,
      .overdue: 0,
      .scheduled: 0,
      .highPriority: 0,
      .all: 0,
      .completed: 0,
    ]
    var calIncomplete: [String: Int] = [:]

    for (index, item) in reminders.enumerated() {
      remMap[item.id] = item
      indexMap[item.id] = index
      if let ext = item.externalId?.trimmingCharacters(in: .whitespacesAndNewlines), !ext.isEmpty {
        extMap[ext] = item
      }
      if let mailMsgID = MailURLBuilder.extractMessageID(from: item.urlString) {
        if mailMsgMap[mailMsgID] == nil || (!item.isCompleted && mailMsgMap[mailMsgID]?.isCompleted == true) {
          mailMsgMap[mailMsgID] = item
        }
      }
      if let pulseAlertID = PulseDeepLinkBuilder.parse(item.urlString) {
        if pulseAlertMap[pulseAlertID] == nil || (!item.isCompleted && pulseAlertMap[pulseAlertID]?.isCompleted == true) {
          pulseAlertMap[pulseAlertID] = item
        }
      }

      let overdue = item.isOverdue(using: boundaries)
      let isToday = !item.isCompleted && item.isDueToday(using: boundaries)

      if item.isCompleted {
        sCounts[.completed, default: 0] += 1
      } else {
        sCounts[.all, default: 0] += 1
        calIncomplete[item.calendarId, default: 0] += 1
        if overdue {
          sCounts[.overdue, default: 0] += 1
        }
        if isToday || overdue {
          sCounts[.today, default: 0] += 1
        }
        if item.dueDate != nil {
          sCounts[.scheduled, default: 0] += 1
        }
        if item.priority == .high {
          sCounts[.highPriority, default: 0] += 1
        }
      }

      displayMap[item.id] = makeRowDisplayInfo(
        for: item,
        overdue: overdue,
        isToday: isToday,
        boundaries: boundaries,
        calendar: cal,
        calMap: calMap
      )
    }

    cachedReminderIndexById = indexMap
    cachedReminderByExternalId = extMap
    cachedMailReminderByMessageID = mailMsgMap
    cachedPulseReminderByAlertID = pulseAlertMap
    if cachedReminderById != remMap {
      cachedReminderById = remMap
    }
    if cachedRowDisplayById != displayMap {
      cachedRowDisplayById = displayMap
    }
    if cachedSmartCounts != sCounts {
      cachedSmartCounts = sCounts
    }
    if cachedCalendarIncompleteCounts != calIncomplete {
      cachedCalendarIncompleteCounts = calIncomplete
    }

    reconcileWeChatLinks(with: remMap, pruneMissing: hasFullLoadSucceeded)
    rebuildWatchedIncompleteReminders(boundaries: boundaries, displayMap: displayMap)
    rebuildFilteredBucketsOnly(now: now, boundaries: boundaries)
    bumpReconciliationAndNotify()
  }

  private func bumpReconciliationAndNotify() {
    reconciliationRevision &+= 1
    onRemindersCatalogOrItemsChanged?()
  }

  private func rebuildWatchedIncompleteReminders(
    boundaries precomputedBoundaries: ReminderDateBoundaries? = nil,
    displayMap precomputedDisplayMap: [String: ReminderRowDisplayInfo]? = nil
  ) {
    let boundaries = precomputedBoundaries ?? ReminderDateBoundaries(now: nowProvider(), calendar: ReminderItem.gregorianCalendar)
    let displayMap = precomputedDisplayMap ?? cachedRowDisplayById
    let watched = watchedCalendarIDs

    var matching = reminders.filter { item in
      !item.isCompleted && watched.contains(item.calendarId)
    }

    matching.sort { lhs, rhs in
      let lOverdue = displayMap[lhs.id]?.isOverdue ?? lhs.isOverdue(using: boundaries)
      let rOverdue = displayMap[rhs.id]?.isOverdue ?? rhs.isOverdue(using: boundaries)
      if lOverdue != rOverdue {
        return lOverdue && !rOverdue
      }

      switch (lhs.dueDateTime, rhs.dueDateTime) {
      case (.some(let lDue), .some(let rDue)):
        if lDue != rDue { return lDue < rDue }
      case (.some, .none):
        return true
      case (.none, .some):
        return false
      case (.none, .none):
        break
      }

      if lhs.priority.sortWeight != rhs.priority.sortWeight {
        return lhs.priority.sortWeight > rhs.priority.sortWeight
      }

      let lCreate = lhs.creationDate ?? .distantPast
      let rCreate = rhs.creationDate ?? .distantPast
      if lCreate != rCreate {
        return lCreate > rCreate
      }

      return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
    }

    var todayBucket: [ReminderItem] = []
    var upcomingBucket: [ReminderItem] = []
    var overdueTotal = 0
    for item in matching {
      let info = displayMap[item.id]
      let isOverdue = info?.isOverdue ?? item.isOverdue(using: boundaries)
      let isToday = info?.isToday ?? (!item.isCompleted && item.isDueToday(using: boundaries))
      if isOverdue {
        overdueTotal += 1
      }
      if isOverdue || isToday {
        todayBucket.append(item)
      } else {
        upcomingBucket.append(item)
      }
    }

    let overdueChanged = watchedOverdueCount != overdueTotal
    if overdueChanged {
      watchedOverdueCount = overdueTotal
    }
    if watchedUpcomingReminders != upcomingBucket {
      watchedUpcomingReminders = upcomingBucket
    }
    if watchedTodayReminders != todayBucket {
      watchedTodayReminders = todayBucket
    }
    if watchedIncompleteReminders != matching {
      watchedIncompleteReminders = matching
    } else if overdueChanged {
      onWatchedRemindersChanged?()
    }
  }

  func applyReminderPatch(_ newItem: ReminderItem, at index: Int) {
    guard index >= 0 && index < reminders.count else { return }
    let oldItem = reminders[index]
    guard oldItem != newItem else { return }

    let now = nowProvider()
    let cal = ReminderItem.gregorianCalendar
    guard lastDerivedNow != .distantPast, cal.isDate(now, inSameDayAs: lastDerivedNow) else {
      isBatchUpdating = true
      reminders[index] = newItem
      isBatchUpdating = false
      rebuildDerivedState()
      return
    }

    let boundaries = ReminderDateBoundaries(now: now, calendar: cal)
    lastDerivedNow = now

    let oldDisplay = cachedRowDisplayById[oldItem.id]
    let oldOverdue = oldDisplay?.isOverdue ?? oldItem.isOverdue(using: boundaries)
    let oldIsToday = oldDisplay?.isToday ?? (!oldItem.isCompleted && oldItem.isDueToday(using: boundaries))

    let newOverdue = newItem.isOverdue(using: boundaries)
    let newIsToday = !newItem.isCompleted && newItem.isDueToday(using: boundaries)

    isBatchUpdating = true
    reminders[index] = newItem
    isBatchUpdating = false

    cachedReminderById[newItem.id] = newItem
    cachedReminderIndexById[newItem.id] = index

    if let oldExt = oldItem.externalId?.trimmingCharacters(in: .whitespacesAndNewlines), !oldExt.isEmpty {
      cachedReminderByExternalId.removeValue(forKey: oldExt)
    }
    if let newExt = newItem.externalId?.trimmingCharacters(in: .whitespacesAndNewlines), !newExt.isEmpty {
      cachedReminderByExternalId[newExt] = newItem
      explicitlyDeletedReminderKeys.remove(newExt)
    }
    explicitlyDeletedReminderKeys.remove(newItem.id)

    if let oldMailID = MailURLBuilder.extractMessageID(from: oldItem.urlString),
       cachedMailReminderByMessageID[oldMailID]?.id == oldItem.id {
      cachedMailReminderByMessageID.removeValue(forKey: oldMailID)
    }
    if let newMailID = MailURLBuilder.extractMessageID(from: newItem.urlString) {
      cachedMailReminderByMessageID[newMailID] = newItem
    }
    if let oldPulseID = PulseDeepLinkBuilder.parse(oldItem.urlString),
       cachedPulseReminderByAlertID[oldPulseID]?.id == oldItem.id {
      cachedPulseReminderByAlertID.removeValue(forKey: oldPulseID)
    }
    if let newPulseID = PulseDeepLinkBuilder.parse(newItem.urlString) {
      cachedPulseReminderByAlertID[newPulseID] = newItem
    }
    if let parsedWeChat = WeChatDeepLinkBuilder.parse(newItem.urlString), !parsedWeChat.recordID.isEmpty {
      if wechatReminderIDByRecordID[parsedWeChat.recordID] != newItem.id {
        wechatReminderIDByRecordID[parsedWeChat.recordID] = newItem.id
      }
    }

    var sCounts = cachedSmartCounts
    var calIncomplete = cachedCalendarIncompleteCounts

    adjustCounts(
      for: oldItem,
      overdue: oldOverdue,
      isToday: oldIsToday,
      delta: -1,
      smartCounts: &sCounts,
      calendarIncomplete: &calIncomplete
    )
    adjustCounts(
      for: newItem,
      overdue: newOverdue,
      isToday: newIsToday,
      delta: 1,
      smartCounts: &sCounts,
      calendarIncomplete: &calIncomplete
    )

    if cachedSmartCounts != sCounts {
      cachedSmartCounts = sCounts
    }
    if cachedCalendarIncompleteCounts != calIncomplete {
      cachedCalendarIncompleteCounts = calIncomplete
    }

    let newDisplay = makeRowDisplayInfo(
      for: newItem,
      overdue: newOverdue,
      isToday: newIsToday,
      boundaries: boundaries,
      calendar: cal,
      calMap: cachedCalendarById
    )
    if cachedRowDisplayById[newItem.id] != newDisplay {
      cachedRowDisplayById[newItem.id] = newDisplay
    }

    rebuildWatchedIncompleteReminders(boundaries: boundaries, displayMap: cachedRowDisplayById)

    let trimmedQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    let wasInFiltered = cachedFilteredIdSet.contains(oldItem.id)
    let nowMatchesFilter = matchesActiveFilters(
      newItem,
      boundaries: boundaries,
      displayInfo: newDisplay,
      trimmedQuery: trimmedQuery
    )

    if wasInFiltered || nowMatchesFilter {
      rebuildFilteredBucketsOnly(now: now, boundaries: boundaries)
    }

    if oldItem.externalId != newItem.externalId || oldItem.urlString != newItem.urlString {
      bumpReconciliationAndNotify()
    }
  }

  private func adjustCounts(
    for item: ReminderItem,
    overdue: Bool,
    isToday: Bool,
    delta: Int,
    smartCounts: inout [ReminderSmartView: Int],
    calendarIncomplete: inout [String: Int]
  ) {
    if item.isCompleted {
      smartCounts[.completed, default: 0] += delta
    } else {
      smartCounts[.all, default: 0] += delta
      calendarIncomplete[item.calendarId, default: 0] += delta
      if overdue {
        smartCounts[.overdue, default: 0] += delta
      }
      if isToday || overdue {
        smartCounts[.today, default: 0] += delta
      }
      if item.dueDate != nil {
        smartCounts[.scheduled, default: 0] += delta
      }
      if item.priority == .high {
        smartCounts[.highPriority, default: 0] += delta
      }
    }
  }

  private func makeRowDisplayInfo(
    for item: ReminderItem,
    overdue: Bool,
    isToday: Bool,
    boundaries: ReminderDateBoundaries,
    calendar: Calendar,
    calMap: [String: ReminderCalendarItem]
  ) -> ReminderRowDisplayInfo {
    let trimmedNotes = item.notes.trimmingCharacters(in: .whitespacesAndNewlines)
    let firstLine = trimmedNotes.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init)
    let notesPreview: String? = (firstLine?.isEmpty == false) ? firstLine : nil
    let hasURL = !item.urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let cal = calMap[item.calendarId]
    let colorHex = cal?.colorHex ?? "#E60012"

    return ReminderRowDisplayInfo(
      isOverdue: overdue,
      isToday: isToday,
      dueBadgeText: item.compactDueBadgeText(using: boundaries, calendar: calendar),
      notesPreview: notesPreview,
      hasURL: hasURL,
      isMailLink: item.isMailLink,
      isWeChatLink: item.isWeChatLink,
      isPulseLink: item.isPulseLink,
      calendarTitle: cal?.title,
      calendarColorHex: colorHex,
      listColor: Color(hexString: colorHex)
    )
  }

  private func matchesActiveFilters(
    _ item: ReminderItem,
    boundaries: ReminderDateBoundaries,
    displayInfo: ReminderRowDisplayInfo?,
    trimmedQuery: String
  ) -> Bool {
    switch selection {
    case .smart(let view):
      if view == .completed {
        if !item.isCompleted { return false }
      } else if !matchesSmartView(item, view: view, boundaries: boundaries, displayInfo: displayInfo) {
        if !(showCompletedInList && item.isCompleted && view == .all) {
          return false
        }
      }
    case .list(let calId):
      guard item.calendarId == calId else { return false }
      if !showCompletedInList && item.isCompleted { return false }
    }

    if let filterPriority, item.priority != filterPriority {
      return false
    }

    if !trimmedQuery.isEmpty {
      let hit = item.title.localizedCaseInsensitiveContains(trimmedQuery)
        || item.notes.localizedCaseInsensitiveContains(trimmedQuery)
        || item.urlString.localizedCaseInsensitiveContains(trimmedQuery)
      if !hit { return false }
    }

    return true
  }

  private func rebuildFilteredBucketsOnly(now: Date? = nil, boundaries precomputedBoundaries: ReminderDateBoundaries? = nil) {
    let refNow = now ?? nowProvider()
    let boundaries = precomputedBoundaries ?? ReminderDateBoundaries(now: refNow, calendar: ReminderItem.gregorianCalendar)
    let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    var filtered: [ReminderItem] = []
    filtered.reserveCapacity(reminders.count)

    for item in reminders {
      let display = cachedRowDisplayById[item.id]
      if matchesActiveFilters(item, boundaries: boundaries, displayInfo: display, trimmedQuery: query) {
        filtered.append(item)
      }
    }

    if sortOrder == .remindTime {
      var decorated = filtered.map { item -> (item: ReminderItem, dueSortTime: TimeInterval?) in
        let dt = item.dueDateTime ?? item.dueDate
        return (item, dt?.timeIntervalSinceReferenceDate)
      }
      decorated.sort { lhs, rhs in
        switch (lhs.dueSortTime, rhs.dueSortTime) {
        case (.some, .none): return true
        case (.none, .some): return false
        case (.some(let lTime), .some(let rTime)):
          if lTime != rTime { return lTime < rTime }
        case (.none, .none):
          break
        }
        let lCreate = lhs.item.creationDate ?? .distantPast
        let rCreate = rhs.item.creationDate ?? .distantPast
        if lCreate != rCreate { return lCreate > rCreate }
        return lhs.item.title.localizedStandardCompare(rhs.item.title) == .orderedAscending
      }
      filtered = decorated.map(\.item)
    } else {
      filtered.sort { lhs, rhs in
        switch sortOrder {
        case .remindTime:
          break
        case .priority:
          if lhs.priority.sortWeight != rhs.priority.sortWeight {
            return lhs.priority.sortWeight > rhs.priority.sortWeight
          }
        case .createdAt:
          let lCreate = lhs.creationDate ?? .distantPast
          let rCreate = rhs.creationDate ?? .distantPast
          if lCreate != rCreate { return lCreate > rCreate }
        case .title:
          let cmp = lhs.title.localizedStandardCompare(rhs.title)
          if cmp != .orderedSame { return cmp == .orderedAscending }
        }

        let lCreate = lhs.creationDate ?? .distantPast
        let rCreate = rhs.creationDate ?? .distantPast
        if lCreate != rCreate { return lCreate > rCreate }
        return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
      }
    }

    cachedFilteredIdSet = Set(filtered.map(\.id))
    if cachedFilteredReminders != filtered {
      cachedFilteredReminders = filtered
    }

    var overdue: [ReminderItem] = []
    var pending: [ReminderItem] = []
    var completed: [ReminderItem] = []
    for item in filtered {
      if item.isCompleted {
        completed.append(item)
      } else if cachedRowDisplayById[item.id]?.isOverdue ?? item.isOverdue(using: boundaries) {
        overdue.append(item)
      } else {
        pending.append(item)
      }
    }
    if cachedOverdueReminders != overdue {
      cachedOverdueReminders = overdue
    }
    if cachedPendingReminders != pending {
      cachedPendingReminders = pending
    }
    if cachedCompletedReminders != completed {
      cachedCompletedReminders = completed
    }
  }

  private func groupedCalendarsEqual(
    _ lhs: [(sourceTitle: String, calendars: [ReminderCalendarItem])],
    _ rhs: [(sourceTitle: String, calendars: [ReminderCalendarItem])]
  ) -> Bool {
    guard lhs.count == rhs.count else { return false }
    for (l, r) in zip(lhs, rhs) {
      if l.sourceTitle != r.sourceTitle || l.calendars != r.calendars {
        return false
      }
    }
    return true
  }

  // MARK: - Lifecycle & Authorization

  /// 轻量刷新未完成徽章 `[今 N | 待 M]`：在用户尚未打开待办全量视图前仅调用 `fetchIncomplete()` 避免拉取海量历史已完成事项。
  func refreshIncompleteBadgeIfAuthorized() async {
    let status = backend.authorizationStatus()
    if authState != status {
      authState = status
    }
    guard status.isAuthorized else { return }
    startObservingBackendIfNeeded()
    if hasIncompleteLoadSucceeded,
       nowProvider().timeIntervalSince(lastSuccessfulSyncAt) < Self.foregroundRefreshThrottleInterval {
      return
    }
    await refreshInternal(includeCompleted: hasFullLoadSucceeded, showToast: false)
  }

  func ensureFullLoadedIfAuthorized() async {
    let status = backend.authorizationStatus()
    if authState != status {
      authState = status
    }
    guard status.isAuthorized else { return }
    startObservingBackendIfNeeded()
    if !hasFullLoadSucceeded {
      await refreshInternal(includeCompleted: true, showToast: false)
    }
  }

  func refreshIfAuthorized() async {
    let status = backend.authorizationStatus()
    if authState != status {
      authState = status
    }
    guard status.isAuthorized else { return }
    startObservingBackendIfNeeded()
    await refresh(showToast: false)
  }

  func bootstrapWhenWindowOpens() async {
    await ensureFullLoadedIfAuthorized()
  }

  func requestAccess() async {
    do {
      let status = try await backend.requestFullAccess()
      if authState != status {
        authState = status
      }
      if status.isAuthorized {
        startObservingBackendIfNeeded()
        await refresh(showToast: false)
        showHud("已连接本机「提醒事项」", tag: "EventKit")
      } else {
        errorBanner = "未获得完全访问权限，请在系统设置中授权。"
      }
    } catch {
      let status = backend.authorizationStatus()
      if authState != status {
        authState = status
      }
      errorBanner = "请求权限失败：\(error.localizedDescription)"
    }
  }

  func openSystemRemindersPrivacySettings() {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Reminders") {
      if let urlOpener {
        urlOpener(url)
      } else {
        NSWorkspace.shared.open(url)
      }
    }
  }

  func refresh(showToast: Bool = false) async {
    await refreshInternal(includeCompleted: true, showToast: showToast)
  }

  func refreshInternal(includeCompleted: Bool, showToast: Bool) async {
    while let activeEntry = lifecycle.currentRefreshEntry() {
      await activeEntry.task.value
      if !includeCompleted || activeEntry.includesCompleted || hasFullLoadSucceeded {
        if showToast && errorBanner == nil {
          showHud("已完成本机提醒事项双向同步", tag: "EventKit")
        }
        return
      }
    }

    let refreshID = UUID()
    let task = Task { [weak self] in
      guard let self else { return }
      let status = self.backend.authorizationStatus()
      if self.authState != status {
        self.authState = status
      }
      guard status.isAuthorized else { return }
      let showSyncIndicator = showToast || !self.hasIncompleteLoadSucceeded
      if showSyncIndicator && !self.isSyncing {
        self.isSyncing = true
      }
      if self.errorBanner != nil {
        self.errorBanner = nil
      }
      defer {
        if showSyncIndicator && self.isSyncing {
          self.isSyncing = false
        }
      }

      do {
        let result = includeCompleted
          ? try await self.backend.fetchAll()
          : try await self.backend.fetchIncomplete()
        let sources = await self.backend.fetchAvailableSourcesAsync()
        self.hasFetchedAvailableSources = true
        if self.cachedAvailableSources != sources {
          self.cachedAvailableSources = sources
        }

        let wasFirstLoad = !self.hasIncompleteLoadSucceeded
        let wasFirstFullLoad = includeCompleted && !self.hasFullLoadSucceeded
        self.hasIncompleteLoadSucceeded = true
        if includeCompleted {
          self.hasFullLoadSucceeded = true
        }
        self.lastSuccessfulSyncAt = self.nowProvider()

        let calendarsChanged = self.calendars != result.calendars
        let remindersChanged = self.reminders != result.reminders
        let needsWatchedInit = !self.watchedInitialized && !result.calendars.isEmpty

        if calendarsChanged || remindersChanged || needsWatchedInit || wasFirstLoad || wasFirstFullLoad {
          self.performBatchUpdate {
            if calendarsChanged {
              self.calendars = result.calendars
            } else {
              self.reconcileWatchedCalendarsWithLoadedList()
            }
            if remindersChanged {
              self.reminders = result.reminders
            }
          }
        }

        if self.quickCalendarId == nil || self.cachedCalendarById[self.quickCalendarId ?? ""] == nil {
          let nextCalId = self.preferredNotchCreationCalendarID
          let resolved = nextCalId.isEmpty ? nil : nextCalId
          if self.quickCalendarId != resolved {
            self.quickCalendarId = resolved
          }
        }

        if let selectedReminderId = self.selectedReminderId,
           self.cachedReminderById[selectedReminderId] == nil {
          let nextSel = self.cachedFilteredReminders.first?.id
          if self.selectedReminderId != nextSel {
            self.selectedReminderId = nextSel
          }
        } else if self.selectedReminderId == nil {
          let nextSel = self.cachedFilteredReminders.first?.id
          if self.selectedReminderId != nextSel {
            self.selectedReminderId = nextSel
          }
        }

        if calendarsChanged || remindersChanged || showToast || wasFirstLoad {
          let nextSyncText = "刚刚同步 · \(ReminderStoreFormatters.hhmm.string(from: self.nowProvider()))"
          if self.lastSyncText != nextSyncText {
            self.lastSyncText = nextSyncText
          }
        }

        if showToast {
          self.showHud("已完成本机提醒事项双向同步", tag: "EventKit")
        }
      } catch {
        self.errorBanner = "读取本机提醒事项失败：\(error.localizedDescription)"
      }
    }
    lifecycle.setRefreshEntry(
      RemindersLifecycleBag.RefreshEntry(
        id: refreshID,
        includesCompleted: includeCompleted,
        task: task
      )
    )
    await task.value
    lifecycle.clearRefreshEntryIfMatching(id: refreshID)
  }

  private func startObservingBackendIfNeeded() {
    guard !hasStartedObserving else { return }
    hasStartedObserving = true
    backend.startObservingChanges { [weak self] in
      Task { @MainActor [weak self] in
        guard let self else { return }
        guard self.inFlightSelfWrites == 0, self.nowProvider() >= self.selfWriteSuppressUntil else {
          return
        }
        self.scheduleDebouncedRefresh()
      }
    }
  }

  func withSelfWriteSuppression<T>(_ operation: () async throws -> T) async rethrows -> T {
    inFlightSelfWrites += 1
    defer {
      inFlightSelfWrites = max(0, inFlightSelfWrites - 1)
      selfWriteSuppressUntil = nowProvider().addingTimeInterval(0.9)
    }
    return try await operation()
  }

  private func scheduleDebouncedRefresh() {
    let task = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 300_000_000)
      guard !Task.isCancelled, let self else { return }
      await self.refreshInternal(includeCompleted: self.hasFullLoadSucceeded, showToast: false)
    }
    lifecycle.setChangeDebounceTask(task)
  }

  // MARK: - Selection & Triggers

  func selectSidebar(_ newSelection: ReminderSidebarSelection) {
    if selection != newSelection {
      selection = newSelection
    }
    if case .list(let calId) = newSelection,
       cachedCalendarById[calId]?.allowsModifications != false,
       quickCalendarId != calId {
      quickCalendarId = calId
    }
    if let current = selectedReminderId, !cachedFilteredIdSet.contains(current) {
      let nextSel = filteredReminders.first?.id
      if selectedReminderId != nextSel {
        selectedReminderId = nextSel
      }
    } else if selectedReminderId == nil {
      let nextSel = filteredReminders.first?.id
      if selectedReminderId != nextSel {
        selectedReminderId = nextSel
      }
    }
  }

  func triggerFocusQuickInput() {
    focusQuickInputTrigger += 1
  }

  func triggerFocusSearch() {
    focusSearchTrigger += 1
  }

  func clearQuickDateTime() {
    if quickDueDate != nil { quickDueDate = nil }
    if quickHasTime { quickHasTime = false }
    if quickIsUrgent { quickIsUrgent = false }
  }

  func applyQuickDuePreset(_ preset: ReminderDuePreset) {
    let resolved = preset.resolve(now: nowProvider(), calendar: ReminderItem.gregorianCalendar)
    quickDueDate = resolved.dueDate
    quickHasTime = resolved.hasTime
    quickTimeHour = resolved.hour
    quickTimeMinute = resolved.minute
    if resolved.dueDate == nil || !resolved.hasTime {
      if quickIsUrgent { quickIsUrgent = false }
    }
  }

  func matchingQuickDuePreset() -> ReminderDuePreset? {
    let now = nowProvider()
    let cal = ReminderItem.gregorianCalendar
    for preset in ReminderDuePreset.allCases {
      if preset.matches(
        dueDate: quickDueDate,
        hasTime: quickHasTime,
        hour: quickTimeHour,
        minute: quickTimeMinute,
        now: now,
        calendar: cal
      ) {
        return preset
      }
    }
    return nil
  }

  func toggleQuickUrgent() {
    quickIsUrgent.toggle()
    if quickIsUrgent {
      if quickDueDate == nil {
        quickDueDate = nowProvider()
      }
      if !quickHasTime {
        quickHasTime = true
      }
    }
  }

  // MARK: - Reminder CRUD

  func createFromQuickBar() async {
    let trimmed = quickTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else {
      triggerFocusQuickInput()
      return
    }

    let targetCalId: String = {
      if let qid = quickCalendarId,
         let qCal = cachedCalendarById[qid],
         qCal.allowsModifications {
        return qid
      }
      return preferredNotchCreationCalendarID
    }()

    var dueDate = quickDueDate
    var hasTime = quickHasTime
    if quickIsUrgent {
      if dueDate == nil { dueDate = nowProvider() }
      hasTime = true
    }

    let draft = ReminderDraft(
      calendarId: targetCalId,
      title: trimmed,
      dueDate: dueDate,
      hasTime: hasTime,
      dueTimeHour: quickTimeHour,
      dueTimeMinute: quickTimeMinute,
      isUrgent: quickIsUrgent,
      recurrence: .none,
      earlyReminder: .none,
      priority: quickPriority
    )

    do {
      let created = try await withSelfWriteSuppression {
        try await backend.createReminder(draft)
      }
      reminders.insert(created, at: 0)
      selectedReminderId = created.id
      quickTitle = ""
      if quickIsUrgent { quickIsUrgent = false }
      pushUndoAction(.deleteCreated(id: created.id))
      showHud("已创建提醒「\(created.title)」", tag: "EventKit", canUndo: true)
    } catch {
      errorBanner = "创建提醒失败：\(error.localizedDescription)"
    }
  }

  /// 刘海快速新建待办的推荐默认列表：优先使用用户指定的默认写入列表，其次取已纳入刘海 `[今/待]` 监控的可写列表。
  var preferredNotchCreationCalendarID: String {
    let writablePool = writableCalendars
    if let pref = preferredMailTargetCalendarID,
       !pref.isEmpty,
       writablePool.contains(where: { $0.id == pref })
    {
      return pref
    }
    let watchedWritable = writablePool.filter { watchedCalendarIDs.contains($0.id) }
    if let watchedDefault = watchedWritable.first(where: \.isDefault) {
      return watchedDefault.id
    }
    if let firstWatched = watchedWritable.first {
      return firstWatched.id
    }
    return writablePool.first(where: \.isDefault)?.id
      ?? writablePool.first?.id
      ?? calendars.first(where: \.isDefault)?.id
      ?? calendars.first?.id
      ?? ""
  }

  /// 供刘海「＋ 待办」弹窗直接创建本机 EventKit 提醒事项并即时同步列表与撤销栈。
  @discardableResult
  func createReminderFromNotch(
    title: String,
    notes: String = "",
    calendarID: String? = nil,
    dueDate: Date? = nil,
    hasTime: Bool = false,
    dueTimeHour: Int = 9,
    dueTimeMinute: Int = 0,
    priority: ReminderPriority = .none
  ) async throws -> ReminderItem {
    let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedNotes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
    let writablePool = writableCalendars
    let resolvedCalID: String = {
      if let cid = calendarID,
         !cid.isEmpty,
         let cal = cachedCalendarById[cid] ?? writablePool.first(where: { $0.id == cid }),
         cal.allowsModifications
      {
        return cid
      }
      return preferredNotchCreationCalendarID
    }()

    let draft = ReminderDraft(
      calendarId: resolvedCalID,
      title: trimmedTitle,
      notes: trimmedNotes,
      dueDate: dueDate,
      hasTime: dueDate != nil ? hasTime : false,
      dueTimeHour: dueTimeHour,
      dueTimeMinute: dueTimeMinute,
      isUrgent: false,
      recurrence: .none,
      earlyReminder: .none,
      priority: priority
    )

    let created = try await withSelfWriteSuppression {
      try await backend.createReminder(draft)
    }
    reminders.insert(created, at: 0)
    selectedReminderId = created.id
    pushUndoAction(.deleteCreated(id: created.id))
    showHud("已创建提醒「\(created.title)」", tag: "EventKit", canUndo: true)
    return created
  }

  func applyDuePreset(_ preset: ReminderDuePreset, to reminderID: String) async {
    guard let current = reminder(for: reminderID) else { return }
    let resolved = preset.resolve(now: nowProvider(), calendar: ReminderItem.gregorianCalendar)
    var updated = current
    updated.dueDate = resolved.dueDate
    updated.hasTime = resolved.hasTime
    updated.dueTimeHour = resolved.hour
    updated.dueTimeMinute = resolved.minute
    if resolved.dueDate == nil || !resolved.hasTime {
      updated.isUrgent = false
    }
    await updateReminder(updated, showToast: true)
  }

  func setPriority(_ priority: ReminderPriority, for reminderID: String) async {
    guard let current = reminder(for: reminderID), current.priority != priority else { return }
    var updated = current
    updated.priority = priority
    await updateReminder(updated, showToast: true)
  }

  func moveReminder(_ reminderID: String, toCalendar calendarID: String) async {
    guard let current = reminder(for: reminderID),
          current.calendarId != calendarID,
          let targetCal = cachedCalendarById[calendarID] ?? calendars.first(where: { $0.id == calendarID }),
          targetCal.allowsModifications else {
      return
    }
    var updated = current
    updated.calendarId = calendarID
    await updateReminder(updated, showToast: true)
  }

  func updateReminder(_ updated: ReminderItem, showToast: Bool = false) async {
    var candidate = updated
    if candidate.isUrgent {
      if candidate.dueDate == nil {
        candidate.dueDate = nowProvider()
      }
      if !candidate.hasTime {
        candidate.hasTime = true
      }
    }

    if let idx = indexForReminder(id: candidate.id), reminders[idx] != candidate {
      applyReminderPatch(candidate, at: idx)
    }

    do {
      let saved = try await withSelfWriteSuppression {
        try await backend.updateReminder(candidate)
      }
      if let idx = indexForReminder(id: candidate.id), reminders[idx] != saved {
        applyReminderPatch(saved, at: idx)
      }
      lastSyncText = "已同步 · \(ReminderStoreFormatters.hhmm.string(from: nowProvider()))"
      if showToast {
        showHud("已更新提醒「\(saved.title)」", tag: "EventKit")
      }
    } catch {
      errorBanner = "保存提醒失败：\(error.localizedDescription)"
      await refreshInternal(includeCompleted: hasFullLoadSucceeded, showToast: false)
    }
  }

  func toggleComplete(_ id: String) async {
    guard let idx = indexForReminder(id: id) else { return }
    let snapshot = reminders[idx]
    var optimistic = snapshot
    optimistic.isCompleted.toggle()
    optimistic.completionDate = optimistic.isCompleted ? nowProvider() : nil
    applyReminderPatch(optimistic, at: idx)

    do {
      let saved = try await withSelfWriteSuppression {
        try await backend.updateReminder(optimistic)
      }
      if let currentIdx = indexForReminder(id: id), reminders[currentIdx] != saved {
        applyReminderPatch(saved, at: currentIdx)
      }
      pushUndoAction(.restoreItem(snapshot))
      showHud(
        saved.isCompleted ? "已完成「\(saved.title)」" : "已恢复待办「\(saved.title)」",
        tag: saved.isCompleted ? "完成" : "恢复",
        canUndo: true
      )
    } catch {
      if let currentIdx = indexForReminder(id: id) {
        applyReminderPatch(snapshot, at: currentIdx)
      }
      errorBanner = "更新完成状态失败：\(error.localizedDescription)"
    }
  }

  func postponeToTomorrow(_ id: String) async {
    guard let idx = indexForReminder(id: id) else { return }
    let snapshot = reminders[idx]
    var optimistic = snapshot
    let cal = ReminderItem.gregorianCalendar
    let tomorrow = cal.date(byAdding: .day, value: 1, to: nowProvider()) ?? nowProvider()
    optimistic.dueDate = cal.startOfDay(for: tomorrow)
    applyReminderPatch(optimistic, at: idx)

    do {
      let saved = try await withSelfWriteSuppression {
        try await backend.updateReminder(optimistic)
      }
      if let currentIdx = indexForReminder(id: id), reminders[currentIdx] != saved {
        applyReminderPatch(saved, at: currentIdx)
      }
      pushUndoAction(.restoreItem(snapshot))
      showHud("已将「\(saved.title)」推迟至明天", tag: "明天", canUndo: true)
    } catch {
      if let currentIdx = indexForReminder(id: id) {
        applyReminderPatch(snapshot, at: currentIdx)
      }
      errorBanner = "推迟提醒失败：\(error.localizedDescription)"
    }
  }

  func deleteReminder(_ id: String) async {
    guard let idx = indexForReminder(id: id) else { return }
    let removed = reminders[idx]
    reminders.remove(at: idx)

    if selectedReminderId == id {
      selectedReminderId = cachedFilteredReminders.first?.id
    }

    do {
      try await withSelfWriteSuppression {
        try await backend.deleteReminder(id: id)
      }
      pushUndoAction(.restoreItem(removed))
      showHud("已删除提醒「\(removed.title)」", tag: "删除", canUndo: true)
    } catch {
      reminders.insert(removed, at: min(idx, reminders.count))
      selectedReminderId = removed.id
      errorBanner = "删除提醒失败：\(error.localizedDescription)"
    }
  }

  func undoLastAction() async {
    guard let action = undoStack.popLast() else { return }
    switch action {
    case .restoreItem(let snapshot):
      do {
        if cachedReminderById[snapshot.id] != nil {
          let saved = try await withSelfWriteSuppression {
            try await backend.updateReminder(snapshot)
          }
          if let idx = indexForReminder(id: snapshot.id) {
            applyReminderPatch(saved, at: idx)
          }
          if selectedReminderId != saved.id {
            selectedReminderId = saved.id
          }
        } else {
          let draft = ReminderDraft(
            calendarId: snapshot.calendarId,
            title: snapshot.title,
            notes: snapshot.notes,
            urlString: snapshot.urlString,
            dueDate: snapshot.dueDate,
            hasTime: snapshot.hasTime,
            dueTimeHour: snapshot.dueTimeHour,
            dueTimeMinute: snapshot.dueTimeMinute,
            isUrgent: snapshot.isUrgent,
            recurrence: snapshot.recurrence,
            earlyReminder: snapshot.earlyReminder,
            priority: snapshot.priority
          )
          let recreated = try await withSelfWriteSuppression {
            var item = try await backend.createReminder(draft)
            if snapshot.isCompleted {
              item.isCompleted = true
              item = try await backend.updateReminder(item)
            }
            return item
          }
          reminders.insert(recreated, at: 0)
          selectedReminderId = recreated.id
        }
        showHud("已撤销上一步操作", tag: "撤销")
      } catch {
        errorBanner = "撤销失败：\(error.localizedDescription)"
      }
    case .deleteCreated(let id):
      do {
        reminders.removeAll { $0.id == id }
        try await withSelfWriteSuppression {
          try await backend.deleteReminder(id: id)
        }
        if selectedReminderId == id {
          selectedReminderId = filteredReminders.first?.id
        }
        showHud("已撤销新建提醒", tag: "撤销")
      } catch {
        errorBanner = "撤销失败：\(error.localizedDescription)"
      }
    }
  }

  // MARK: - Calendar CRUD

  func createCalendar(
    title: String,
    colorHex: String,
    sourceIdentifier: String?,
    includeInWatched: Bool = true
  ) async {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    do {
      let created = try await withSelfWriteSuppression {
        try await backend.createCalendar(
          title: trimmed,
          colorHex: colorHex,
          sourceIdentifier: sourceIdentifier
        )
      }
      performBatchUpdate {
        calendars.append(created)
        if includeInWatched {
          watchedCalendarIDs.insert(created.id)
        }
        selection = .list(created.id)
        quickCalendarId = created.id
      }
      showHud("已创建列表「\(created.title)」", tag: "EventKit")
    } catch {
      errorBanner = "创建列表失败：\(error.localizedDescription)"
    }
  }

  func updateCalendar(id: String, title: String, colorHex: String) async {
    let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    do {
      let updated = try await withSelfWriteSuppression {
        try await backend.updateCalendar(id: id, title: trimmed, colorHex: colorHex)
      }
      if let idx = calendars.firstIndex(where: { $0.id == id }), calendars[idx] != updated {
        calendars[idx] = updated
      }
      showHud("已更新列表「\(updated.title)」", tag: "EventKit")
    } catch {
      errorBanner = "更新列表失败：\(error.localizedDescription)"
    }
  }

  func deleteCalendar(id: String) async {
    guard let cal = cachedCalendarById[id] ?? calendars.first(where: { $0.id == id }) else { return }
    let deletedItems = reminders.filter { $0.calendarId == id }
    let deletedReminderIDs = Set(deletedItems.map(\.id))
    do {
      try await withSelfWriteSuppression {
        try await backend.deleteCalendar(id: id)
      }
      for item in deletedItems {
        explicitlyDeletedReminderKeys.insert(item.id)
        if let ext = item.externalId, !ext.isEmpty {
          explicitlyDeletedReminderKeys.insert(ext)
        }
      }
      performBatchUpdate {
        calendars.removeAll { $0.id == id }
        reminders.removeAll { $0.calendarId == id }
        pruneWeChatLinks(deletedReminderIDs: deletedReminderIDs)
        watchedCalendarIDs.remove(id)
        if preferredMailTargetCalendarID == id {
          preferredMailTargetCalendarID = nil
        }
        if selection == .list(id) {
          selection = .smart(.today)
        }
        if quickCalendarId == id {
          let nextCalId = preferredNotchCreationCalendarID
          quickCalendarId = nextCalId.isEmpty ? nil : nextCalId
        }
      }
      if let sel = selectedReminderId, cachedReminderById[sel] == nil {
        selectedReminderId = filteredReminders.first?.id
      }
      showHud("已删除列表「\(cal.title)」", tag: "EventKit")
    } catch {
      errorBanner = "删除列表失败：\(error.localizedDescription)"
    }
  }

  // MARK: - Helpers

  func indexForReminder(id: String) -> Int? {
    if let idx = cachedReminderIndexById[id], idx < reminders.count, reminders[idx].id == id {
      return idx
    }
    return reminders.firstIndex(where: { $0.id == id })
  }

  func pushUndoAction(_ action: UndoAction) {
    undoStack.append(action)
    if undoStack.count > Self.maxUndoDepth {
      undoStack.removeFirst(undoStack.count - Self.maxUndoDepth)
    }
  }

  func openURL(for string: String) {
    let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    if let parsedWeChat = WeChatDeepLinkBuilder.parse(trimmed),
       let wechatDeepLinkHandler {
      wechatDeepLinkHandler(parsedWeChat.accountID, parsedWeChat.groupID, parsedWeChat.recordID)
      return
    }
    if let parsedPulseAlertID = PulseDeepLinkBuilder.parse(trimmed),
       let pulseDeepLinkHandler {
      pulseDeepLinkHandler(parsedPulseAlertID)
      return
    }
    guard let url = ReminderURLHelper.parseURL(trimmed) else { return }
    if let urlOpener {
      urlOpener(url)
    } else {
      NSWorkspace.shared.open(url)
    }
  }

  func showHud(_ message: String, tag: String? = nil, canUndo: Bool = false) {
    hudToast = ReminderHudToast(message: message, tag: tag, canUndo: canUndo)
    let task = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 3_600_000_000)
      guard !Task.isCancelled else { return }
      self?.hudToast = nil
    }
    lifecycle.setToastDismissTask(task)
  }

  private func matchesSmartView(
    _ item: ReminderItem,
    view: ReminderSmartView,
    boundaries: ReminderDateBoundaries,
    displayInfo: ReminderRowDisplayInfo?
  ) -> Bool {
    switch view {
    case .today:
      guard !item.isCompleted else { return false }
      let isToday = displayInfo?.isToday ?? item.isDueToday(using: boundaries)
      let isOverdue = displayInfo?.isOverdue ?? item.isOverdue(using: boundaries)
      return isToday || isOverdue
    case .overdue:
      return displayInfo?.isOverdue ?? item.isOverdue(using: boundaries)
    case .scheduled:
      return !item.isCompleted && item.dueDate != nil
    case .highPriority:
      return !item.isCompleted && item.priority == .high
    case .all:
      return !item.isCompleted
    case .completed:
      return item.isCompleted
    }
  }
}
