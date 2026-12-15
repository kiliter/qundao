import AppKit
import EventKit
import Foundation
import QundaoCore
import SwiftUI

// MARK: - Internal Color & URL Helpers

private enum ReminderHexColorCache {
  static let lock = NSLock()
  static var cache: [String: Color] = [:]

  static func parseHexRGB(_ hexString: String) -> (r: Double, g: Double, b: Double)? {
    var value: UInt64 = 0
    var count = 0
    for scalar in hexString.unicodeScalars {
      let v = scalar.value
      let digit: UInt64
      if v >= 48 && v <= 57 {
        digit = UInt64(v - 48)
      } else if v >= 65 && v <= 70 {
        digit = UInt64(v - 55)
      } else if v >= 97 && v <= 102 {
        digit = UInt64(v - 87)
      } else {
        continue
      }
      value = (value << 4) | digit
      count += 1
    }
    guard count == 6 else { return nil }
    return (
      r: Double((value >> 16) & 0xFF) / 255.0,
      g: Double((value >> 8) & 0xFF) / 255.0,
      b: Double(value & 0xFF) / 255.0
    )
  }
}

extension Color {
  init(hexString: String) {
    ReminderHexColorCache.lock.lock()
    if let cached = ReminderHexColorCache.cache[hexString] {
      ReminderHexColorCache.lock.unlock()
      self = cached
      return
    }
    ReminderHexColorCache.lock.unlock()

    guard let rgb = ReminderHexColorCache.parseHexRGB(hexString) else {
      self = Color(.sRGB, red: 0.902, green: 0, blue: 0.071, opacity: 1.0)
      return
    }

    let resolved = Color(.sRGB, red: rgb.r, green: rgb.g, blue: rgb.b, opacity: 1.0)

    ReminderHexColorCache.lock.lock()
    if ReminderHexColorCache.cache.count >= 256 {
      ReminderHexColorCache.cache.removeAll(keepingCapacity: true)
    }
    ReminderHexColorCache.cache[hexString] = resolved
    ReminderHexColorCache.lock.unlock()
    self = resolved
  }
}

func hexString(from cgColor: CGColor?) -> String {
  guard let cgColor,
        let nsColor = NSColor(cgColor: cgColor),
        let rgb = nsColor.usingColorSpace(.sRGB) else {
    return "#0B6BCB"
  }
  let r = Int(round(rgb.redComponent * 255.0))
  let g = Int(round(rgb.greenComponent * 255.0))
  let b = Int(round(rgb.blueComponent * 255.0))
  return String(
    format: "#%02X%02X%02X",
    min(255, max(0, r)),
    min(255, max(0, g)),
    min(255, max(0, b))
  )
}

enum ReminderColorPalette {
  static let presetColors: [(name: String, hex: String)] = [
    ("怪盗红", "#E60012"),
    ("系统蓝", "#0B6BCB"),
    ("琥珀黄", "#D97706"),
    ("翡翠绿", "#1D8348"),
    ("珊瑚橙", "#F97316"),
    ("紫罗兰", "#8944AB"),
    ("青碧色", "#0E7490"),
    ("墨岩灰", "#4B5563"),
  ]

  static func cgColor(from hex: String) -> CGColor {
    guard let rgb = ReminderHexColorCache.parseHexRGB(hex) else {
      return NSColor(srgbRed: 0.902, green: 0, blue: 0.071, alpha: 1.0).cgColor
    }
    return NSColor(srgbRed: CGFloat(rgb.r), green: CGFloat(rgb.g), blue: CGFloat(rgb.b), alpha: 1.0).cgColor
  }
}

enum ReminderURLHelper {
  static func parseURL(_ raw: String) -> URL? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }

    if MailURLBuilder.isMailDeepLink(trimmed) {
      return MailURLBuilder.parseOrNormalizeMailURL(trimmed)
    }

    if let parsed = URL(string: trimmed), parsed.scheme != nil {
      return parsed
    }
    return URL(string: "https://\(trimmed)")
  }
}

// MARK: - Urgent Metadata Store

/// Persists local-only "urgent alarm" flags for reminders in UserDefaults because EventKit
/// does not expose Apple's private urgent toggle directly.
final class UrgentMetadataStore: @unchecked Sendable {
  static let userDefaultsKey = "cn.kiliter.qundao.reminders.urgent"

  private let defaults: UserDefaults
  private let key: String
  private let lock = NSLock()
  private var urgentIDs: Set<String> = []
  private var hasLoaded = false

  init(defaults: UserDefaults = .standard, key: String = UrgentMetadataStore.userDefaultsKey) {
    self.defaults = defaults
    self.key = key
  }

  private func ensureLoadedLocked() {
    guard !hasLoaded else { return }
    let stored = defaults.stringArray(forKey: key) ?? []
    urgentIDs = Set(stored)
    hasLoaded = true
  }

  func snapshotIDs() -> Set<String> {
    lock.lock()
    ensureLoadedLocked()
    let copy = urgentIDs
    lock.unlock()
    return copy
  }

  func isUrgent(id: String, externalId: String? = nil) -> Bool {
    lock.lock()
    ensureLoadedLocked()
    defer { lock.unlock() }
    if urgentIDs.contains(id) { return true }
    if let externalId, !externalId.isEmpty, urgentIDs.contains(externalId) {
      return true
    }
    return false
  }

  func setUrgent(_ isUrgent: Bool, id: String, externalId: String? = nil) {
    lock.lock()
    ensureLoadedLocked()
    var changed = false
    if isUrgent {
      if !id.isEmpty, urgentIDs.insert(id).inserted { changed = true }
      if let externalId, !externalId.isEmpty, urgentIDs.insert(externalId).inserted {
        changed = true
      }
    } else {
      if urgentIDs.remove(id) != nil { changed = true }
      if let externalId, !externalId.isEmpty, urgentIDs.remove(externalId) != nil {
        changed = true
      }
    }
    guard changed else {
      lock.unlock()
      return
    }
    let sorted = urgentIDs.sorted()
    lock.unlock()
    defaults.set(sorted, forKey: key)
  }

  func prune(validIDs: Set<String>) {
    lock.lock()
    ensureLoadedLocked()
    let filtered = urgentIDs.intersection(validIDs)
    let changed = filtered != urgentIDs
    urgentIDs = filtered
    let sorted = filtered.sorted()
    lock.unlock()
    if changed {
      defaults.set(sorted, forKey: key)
    }
  }
}

// MARK: - Reminders Backend Protocol & Errors

enum RemindersBackendError: LocalizedError, Equatable, Sendable {
  case notAuthorized
  case calendarNotFound
  case reminderNotFound
  case noWritableSource
  case cannotDeleteDefaultCalendar
  case underlying(String)

  var errorDescription: String? {
    switch self {
    case .notAuthorized:
      return "尚未获得本机提醒事项访问权限"
    case .calendarNotFound:
      return "未找到对应的提醒列表"
    case .reminderNotFound:
      return "未找到对应的提醒事项"
    case .noWritableSource:
      return "当前没有可用于新建列表的 iCloud 或本机账户"
    case .cannotDeleteDefaultCalendar:
      return "系统默认列表不支持删除"
    case .underlying(let message):
      return message
    }
  }
}

protocol RemindersBackendProtocol: AnyObject {
  func authorizationStatus() -> RemindersAuthState
  func requestFullAccess() async throws -> RemindersAuthState
  func availableSources() -> [ReminderSourceInfo]
  func fetchAvailableSourcesAsync() async -> [ReminderSourceInfo]
  func fetchAll() async throws -> (calendars: [ReminderCalendarItem], reminders: [ReminderItem])
  func fetchIncomplete() async throws -> (calendars: [ReminderCalendarItem], reminders: [ReminderItem])
  func createReminder(_ draft: ReminderDraft) async throws -> ReminderItem
  func updateReminder(_ item: ReminderItem) async throws -> ReminderItem
  func deleteReminder(id: String) async throws
  func createCalendar(title: String, colorHex: String, sourceIdentifier: String?) async throws -> ReminderCalendarItem
  func updateCalendar(id: String, title: String, colorHex: String) async throws -> ReminderCalendarItem
  func deleteCalendar(id: String) async throws
  func startObservingChanges(_ onChange: @escaping @Sendable () -> Void)
  func stopObservingChanges()
}

extension RemindersBackendProtocol {
  func fetchIncomplete() async throws -> (calendars: [ReminderCalendarItem], reminders: [ReminderItem]) {
    try await fetchAll()
  }

  func fetchAvailableSourcesAsync() async -> [ReminderSourceInfo] {
    availableSources()
  }
}

// MARK: - EventKit Native Backend

final class EventKitRemindersBackend: RemindersBackendProtocol, @unchecked Sendable {
  private let stateLock = NSLock()
  private var _eventStore: EKEventStore?
  private let urgentStore: UrgentMetadataStore
  private let ekQueue = DispatchQueue(label: "cn.kiliter.qundao.eventkit", qos: .userInitiated)
  private let observerLock = NSLock()
  private var changeObserver: NSObjectProtocol?
  private var isObservingChanges = false
  private var cachedSources: [ReminderSourceInfo]?

  init(eventStore: EKEventStore? = nil, urgentStore: UrgentMetadataStore = UrgentMetadataStore()) {
    self._eventStore = eventStore
    self.urgentStore = urgentStore
  }

  private func getEventStoreOnQueue() -> EKEventStore {
    stateLock.lock()
    if let existing = _eventStore {
      stateLock.unlock()
      return existing
    }
    stateLock.unlock()

    let created = EKEventStore()
    stateLock.lock()
    if let existing = _eventStore {
      stateLock.unlock()
      return existing
    }
    _eventStore = created
    stateLock.unlock()
    return created
  }

  private func runOnQueue<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      ekQueue.async {
        do {
          continuation.resume(returning: try work())
        } catch {
          continuation.resume(throwing: error)
        }
      }
    }
  }

  deinit {
    stopObservingChanges()
  }

  func authorizationStatus() -> RemindersAuthState {
    Self.mapAuthStatus(EKEventStore.authorizationStatus(for: .reminder))
  }

  func requestFullAccess() async throws -> RemindersAuthState {
    let store = try await runOnQueue { self.getEventStoreOnQueue() }
    let granted = try await store.requestFullAccessToReminders()
    let status = Self.mapAuthStatus(EKEventStore.authorizationStatus(for: .reminder))
    if granted && status == .notDetermined {
      return .fullAccess
    }
    return status
  }

  private func readCachedSources() -> [ReminderSourceInfo]? {
    stateLock.withLock { cachedSources }
  }

  private func invalidateCachedSources() {
    stateLock.withLock { cachedSources = nil }
  }

  func availableSources() -> [ReminderSourceInfo] {
    if let cached = readCachedSources() {
      return cached
    }
    if Thread.isMainThread {
      ekQueue.async { [weak self] in
        guard let self else { return }
        let store = self.getEventStoreOnQueue()
        _ = self.computeSources(from: store)
      }
      return []
    }
    return ekQueue.sync {
      let store = self.getEventStoreOnQueue()
      return self.computeSources(from: store)
    }
  }

  func fetchAvailableSourcesAsync() async -> [ReminderSourceInfo] {
    if let cached = readCachedSources() {
      return cached
    }
    return (try? await runOnQueue {
      let store = self.getEventStoreOnQueue()
      return self.computeSources(from: store)
    }) ?? []
  }

  func fetchAll() async throws -> (calendars: [ReminderCalendarItem], reminders: [ReminderItem]) {
    try await fetchReminders(incompleteOnly: false)
  }

  func fetchIncomplete() async throws -> (calendars: [ReminderCalendarItem], reminders: [ReminderItem]) {
    try await fetchReminders(incompleteOnly: true)
  }

  private func fetchReminders(incompleteOnly: Bool) async throws -> (calendars: [ReminderCalendarItem], reminders: [ReminderItem]) {
    guard authorizationStatus().isAuthorized else {
      throw RemindersBackendError.notAuthorized
    }

    return try await withCheckedThrowingContinuation { continuation in
      ekQueue.async {
        let store = self.getEventStoreOnQueue()
        _ = self.computeSources(from: store)

        let defaultID = store.defaultCalendarForNewReminders()?.calendarIdentifier
        let ekCalendars = store.calendars(for: .reminder)
        let calendars = ekCalendars.map { cal in
          self.mapCalendar(cal, defaultCalendarID: defaultID)
        }.sorted { lhs, rhs in
          if lhs.sourceTitle != rhs.sourceTitle {
            if lhs.sourceTitle == "iCloud" { return true }
            if rhs.sourceTitle == "iCloud" { return false }
            return lhs.sourceTitle < rhs.sourceTitle
          }
          if lhs.isDefault != rhs.isDefault {
            return lhs.isDefault && !rhs.isDefault
          }
          return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }

        if ekCalendars.isEmpty {
          continuation.resume(returning: (calendars, []))
          return
        }

        let predicate = incompleteOnly
          ? store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: ekCalendars)
          : store.predicateForReminders(in: ekCalendars)
        store.fetchReminders(matching: predicate) { fetched in
          self.ekQueue.async {
            let ekReminders = fetched ?? []
            let urgentSnapshot = self.urgentStore.snapshotIDs()
            var items: [ReminderItem] = []
            items.reserveCapacity(ekReminders.count)
            var validUrgentKeys = Set<String>()
            if !incompleteOnly {
              validUrgentKeys.reserveCapacity(ekReminders.count * 2)
            }

            for ekReminder in ekReminders {
              let item = self.mapReminder(ekReminder, urgentIDs: urgentSnapshot)
              items.append(item)
              if !incompleteOnly {
                validUrgentKeys.insert(item.id)
                if let ext = item.externalId, !ext.isEmpty {
                  validUrgentKeys.insert(ext)
                }
              }
            }
            if !incompleteOnly {
              self.urgentStore.prune(validIDs: validUrgentKeys)
            }
            continuation.resume(returning: (calendars, items))
          }
        }
      }
    }
  }

  func createReminder(_ draft: ReminderDraft) async throws -> ReminderItem {
    guard authorizationStatus().isAuthorized else {
      throw RemindersBackendError.notAuthorized
    }
    return try await runOnQueue {
      let store = self.getEventStoreOnQueue()
      guard let calendar = self.findCalendar(id: draft.calendarId, in: store)
        ?? store.defaultCalendarForNewReminders() else {
        throw RemindersBackendError.calendarNotFound
      }

      let ekReminder = EKReminder(eventStore: store)
      ekReminder.calendar = calendar
      let draftItem = ReminderItem(
        id: ekReminder.calendarItemIdentifier,
        externalId: ekReminder.calendarItemExternalIdentifier,
        calendarId: calendar.calendarIdentifier,
        title: draft.title,
        notes: draft.notes,
        urlString: draft.urlString,
        dueDate: draft.dueDate,
        hasTime: draft.hasTime,
        dueTimeHour: draft.dueTimeHour,
        dueTimeMinute: draft.dueTimeMinute,
        isUrgent: draft.isUrgent,
        recurrence: draft.recurrence,
        earlyReminder: draft.earlyReminder,
        priority: draft.priority,
        isCompleted: false
      )
      self.applyFields(from: draftItem, to: ekReminder)

      do {
        try store.save(ekReminder, commit: true)
      } catch {
        throw RemindersBackendError.underlying(error.localizedDescription)
      }

      self.urgentStore.setUrgent(
        draft.isUrgent,
        id: ekReminder.calendarItemIdentifier,
        externalId: ekReminder.calendarItemExternalIdentifier
      )
      return self.mapReminder(ekReminder, urgentIDs: nil)
    }
  }

  func updateReminder(_ item: ReminderItem) async throws -> ReminderItem {
    guard authorizationStatus().isAuthorized else {
      throw RemindersBackendError.notAuthorized
    }
    return try await runOnQueue {
      let store = self.getEventStoreOnQueue()
      guard let ekReminder = self.findReminder(id: item.id, externalId: item.externalId, in: store) else {
        throw RemindersBackendError.reminderNotFound
      }
      if let targetCalendar = self.findCalendar(id: item.calendarId, in: store) {
        ekReminder.calendar = targetCalendar
      }

      self.applyFields(from: item, to: ekReminder)

      do {
        try store.save(ekReminder, commit: true)
      } catch {
        throw RemindersBackendError.underlying(error.localizedDescription)
      }

      self.urgentStore.setUrgent(
        item.isUrgent,
        id: ekReminder.calendarItemIdentifier,
        externalId: ekReminder.calendarItemExternalIdentifier
      )
      return self.mapReminder(ekReminder, urgentIDs: nil)
    }
  }

  func deleteReminder(id: String) async throws {
    guard authorizationStatus().isAuthorized else {
      throw RemindersBackendError.notAuthorized
    }
    try await runOnQueue {
      let store = self.getEventStoreOnQueue()
      guard let ekReminder = self.findReminder(id: id, externalId: nil, in: store) else {
        throw RemindersBackendError.reminderNotFound
      }
      let externalId = ekReminder.calendarItemExternalIdentifier
      do {
        try store.remove(ekReminder, commit: true)
        self.urgentStore.setUrgent(false, id: id, externalId: externalId)
      } catch {
        throw RemindersBackendError.underlying(error.localizedDescription)
      }
    }
  }

  func createCalendar(title: String, colorHex: String, sourceIdentifier: String?) async throws -> ReminderCalendarItem {
    guard authorizationStatus().isAuthorized else {
      throw RemindersBackendError.notAuthorized
    }
    return try await runOnQueue {
      let store = self.getEventStoreOnQueue()
      guard let source = self.resolveWritableSource(preferredIdentifier: sourceIdentifier, in: store) else {
        throw RemindersBackendError.noWritableSource
      }

      let calendar = EKCalendar(for: .reminder, eventStore: store)
      calendar.title = title
      calendar.cgColor = ReminderColorPalette.cgColor(from: colorHex)
      calendar.source = source

      do {
        try store.saveCalendar(calendar, commit: true)
      } catch {
        throw RemindersBackendError.underlying(error.localizedDescription)
      }

      let defaultID = store.defaultCalendarForNewReminders()?.calendarIdentifier
      return self.mapCalendar(calendar, defaultCalendarID: defaultID)
    }
  }

  func updateCalendar(id: String, title: String, colorHex: String) async throws -> ReminderCalendarItem {
    guard authorizationStatus().isAuthorized else {
      throw RemindersBackendError.notAuthorized
    }
    return try await runOnQueue {
      let store = self.getEventStoreOnQueue()
      guard let calendar = self.findCalendar(id: id, in: store) else {
        throw RemindersBackendError.calendarNotFound
      }
      calendar.title = title
      calendar.cgColor = ReminderColorPalette.cgColor(from: colorHex)

      do {
        try store.saveCalendar(calendar, commit: true)
      } catch {
        throw RemindersBackendError.underlying(error.localizedDescription)
      }

      let defaultID = store.defaultCalendarForNewReminders()?.calendarIdentifier
      return self.mapCalendar(calendar, defaultCalendarID: defaultID)
    }
  }

  func deleteCalendar(id: String) async throws {
    guard authorizationStatus().isAuthorized else {
      throw RemindersBackendError.notAuthorized
    }
    try await runOnQueue {
      let store = self.getEventStoreOnQueue()
      guard let calendar = self.findCalendar(id: id, in: store) else {
        throw RemindersBackendError.calendarNotFound
      }
      if calendar.calendarIdentifier == store.defaultCalendarForNewReminders()?.calendarIdentifier {
        throw RemindersBackendError.cannotDeleteDefaultCalendar
      }
      do {
        try store.removeCalendar(calendar, commit: true)
      } catch {
        throw RemindersBackendError.underlying(error.localizedDescription)
      }
    }
  }

  func startObservingChanges(_ onChange: @escaping @Sendable () -> Void) {
    observerLock.lock()
    isObservingChanges = true
    observerLock.unlock()

    ekQueue.async { [weak self] in
      guard let self else { return }
      let store = self.getEventStoreOnQueue()
      self.observerLock.lock()
      guard self.isObservingChanges else {
        self.observerLock.unlock()
        return
      }
      if let existing = self.changeObserver {
        NotificationCenter.default.removeObserver(existing)
        self.changeObserver = nil
      }
      self.changeObserver = NotificationCenter.default.addObserver(
        forName: .EKEventStoreChanged,
        object: store,
        queue: nil
      ) { [weak self] _ in
        self?.invalidateCachedSources()
        onChange()
      }
      self.observerLock.unlock()
    }
  }

  func stopObservingChanges() {
    observerLock.lock()
    isObservingChanges = false
    let observer = changeObserver
    changeObserver = nil
    observerLock.unlock()

    if let observer {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  // MARK: - Mapping Helpers

  private func computeSources(from store: EKEventStore) -> [ReminderSourceInfo] {
    let writableSources = store.sources.filter { source in
      source.sourceType == .calDAV || source.sourceType == .local || source.sourceType == .exchange
    }
    var seen = Set<String>()
    var result: [ReminderSourceInfo] = []
    for source in writableSources where !seen.contains(source.sourceIdentifier) {
      seen.insert(source.sourceIdentifier)
      result.append(ReminderSourceInfo(id: source.sourceIdentifier, title: normalizedSourceTitle(source)))
    }
    stateLock.lock()
    cachedSources = result
    stateLock.unlock()
    return result
  }

  private static func mapAuthStatus(_ status: EKAuthorizationStatus) -> RemindersAuthState {
    switch status {
    case .notDetermined: return .notDetermined
    case .fullAccess: return .fullAccess
    case .denied: return .denied
    case .restricted: return .restricted
    case .writeOnly: return .writeOnly
    @unknown default:
      return .notDetermined
    }
  }

  private func normalizedSourceTitle(_ source: EKSource?) -> String {
    guard let source else { return "我的 Mac" }
    if source.sourceType == .local || source.title.localizedCaseInsensitiveContains("on my mac") {
      return "我的 Mac"
    }
    return source.title.isEmpty ? "iCloud" : source.title
  }

  private func resolveWritableSource(preferredIdentifier: String?, in store: EKEventStore) -> EKSource? {
    if let preferredIdentifier,
       !preferredIdentifier.isEmpty,
       let matched = store.sources.first(where: { $0.sourceIdentifier == preferredIdentifier }) {
      return matched
    }
    if let defSource = store.defaultCalendarForNewReminders()?.source {
      return defSource
    }
    if let calDAV = store.sources.first(where: { $0.sourceType == .calDAV }) {
      return calDAV
    }
    if let local = store.sources.first(where: { $0.sourceType == .local }) {
      return local
    }
    return store.sources.first
  }

  private func findCalendar(id: String, in store: EKEventStore) -> EKCalendar? {
    store.calendar(withIdentifier: id)
      ?? store.calendars(for: .reminder).first(where: { $0.calendarIdentifier == id })
  }

  private func findReminder(id: String, externalId: String?, in store: EKEventStore) -> EKReminder? {
    if let item = store.calendarItem(withIdentifier: id) as? EKReminder {
      return item
    }
    if let externalId, !externalId.isEmpty {
      let items = store.calendarItems(withExternalIdentifier: externalId).compactMap { $0 as? EKReminder }
      if let first = items.first {
        return first
      }
    }
    return nil
  }

  private func mapCalendar(_ cal: EKCalendar, defaultCalendarID: String?) -> ReminderCalendarItem {
    ReminderCalendarItem(
      id: cal.calendarIdentifier,
      title: cal.title,
      colorHex: hexString(from: cal.cgColor),
      sourceTitle: normalizedSourceTitle(cal.source),
      sourceIdentifier: cal.source?.sourceIdentifier ?? "",
      isDefault: cal.calendarIdentifier == defaultCalendarID,
      allowsModifications: cal.allowsContentModifications
    )
  }

  private func mapReminder(_ ekReminder: EKReminder, urgentIDs: Set<String>?) -> ReminderItem {
    let gregorian = ReminderItem.gregorianCalendar
    var dueDate: Date?
    var hasTime = false
    var hour = 9
    var minute = 0

    if let comps = ekReminder.dueDateComponents {
      var normalized = comps
      if normalized.calendar == nil {
        normalized.calendar = gregorian
      }
      if let date = normalized.date ?? gregorian.date(from: normalized) {
        dueDate = gregorian.startOfDay(for: date)
        if let h = comps.hour, let m = comps.minute {
          hasTime = true
          hour = h
          minute = m
        }
      }
    }

    let remId = ekReminder.calendarItemIdentifier
    let remExtId = ekReminder.calendarItemExternalIdentifier
    let isUrgent: Bool
    if let urgentIDs {
      isUrgent = urgentIDs.contains(remId)
        || (remExtId.map { !$0.isEmpty && urgentIDs.contains($0) } ?? false)
    } else {
      isUrgent = urgentStore.isUrgent(id: remId, externalId: remExtId)
    }

    let alarms = ekReminder.hasAlarms ? ekReminder.alarms : nil
    var item = ReminderItem(
      id: remId,
      externalId: remExtId,
      calendarId: ekReminder.calendar?.calendarIdentifier ?? "",
      title: ekReminder.title ?? "",
      notes: ekReminder.notes ?? "",
      urlString: ekReminder.url?.absoluteString ?? "",
      dueDate: dueDate,
      hasTime: hasTime,
      dueTimeHour: hour,
      dueTimeMinute: minute,
      isUrgent: isUrgent,
      recurrence: ReminderRecurrence.from(rules: ekReminder.recurrenceRules),
      earlyReminder: .none,
      priority: ReminderPriority(ekPriority: ekReminder.priority),
      isCompleted: ekReminder.isCompleted,
      completionDate: ekReminder.completionDate,
      creationDate: ekReminder.creationDate,
      lastModifiedDate: ekReminder.lastModifiedDate
    )

    if let alarms, !alarms.isEmpty {
      item.earlyReminder = extractEarlyReminder(from: alarms, anchorDate: item.alarmAnchorDate)
    }
    return item
  }

  private func extractEarlyReminder(from alarms: [EKAlarm]?, anchorDate: Date?) -> EarlyReminderOption {
    guard let alarms else { return .none }
    let mutableAlarms = alarms.filter { $0.type != .procedure }
    for alarm in mutableAlarms {
      if alarm.relativeOffset < -30 {
        let matched = EarlyReminderOption.from(offsetSeconds: alarm.relativeOffset)
        if matched != .none { return matched }
      }
      if let absDate = alarm.absoluteDate, let anchorDate {
        let diff = absDate.timeIntervalSince(anchorDate)
        if diff < -30 {
          let matched = EarlyReminderOption.from(offsetSeconds: diff)
          if matched != .none { return matched }
        }
      }
    }
    return .none
  }

  private func applyFields(from item: ReminderItem, to ekReminder: EKReminder) {
    ekReminder.title = item.title
    let trimmedNotes = item.notes.trimmingCharacters(in: .whitespacesAndNewlines)
    ekReminder.notes = trimmedNotes.isEmpty ? nil : item.notes
    ekReminder.url = ReminderURLHelper.parseURL(item.urlString)
    ekReminder.priority = item.priority.rawValue

    if ekReminder.isCompleted != item.isCompleted {
      ekReminder.isCompleted = item.isCompleted
    }
    if !item.isCompleted {
      ekReminder.completionDate = nil
    }

    let gregorian = ReminderItem.gregorianCalendar
    if let dueDate = item.dueDate {
      var comps = gregorian.dateComponents([.year, .month, .day], from: dueDate)
      if item.hasTime || item.isUrgent {
        comps.hour = item.dueTimeHour
        comps.minute = item.dueTimeMinute
        comps.second = 0
      }
      comps.calendar = gregorian
      comps.timeZone = TimeZone.current
      ekReminder.dueDateComponents = comps
      ekReminder.startDateComponents = comps
    } else {
      ekReminder.dueDateComponents = nil
      ekReminder.startDateComponents = nil
    }

    if let rule = item.recurrence.toEKRecurrenceRule() {
      ekReminder.recurrenceRules = [rule]
    } else {
      ekReminder.recurrenceRules = nil
    }

    // Preserve any procedure alarms (macOS forbids modifying/saving modified procedure alarms)
    let preservedProcedureAlarms = (ekReminder.alarms ?? []).filter { $0.type == .procedure }
    var newAlarms: [EKAlarm] = preservedProcedureAlarms

    if (item.hasTime || item.isUrgent), let fireDate = item.dueDateTime {
      let onTimeAlarm = EKAlarm(absoluteDate: fireDate)
      if item.isUrgent {
        onTimeAlarm.soundName = "Glass"
      }
      newAlarms.append(onTimeAlarm)
    }

    if let offset = item.earlyReminder.offsetSeconds, let anchor = item.alarmAnchorDate {
      let earlyAlarm = EKAlarm(absoluteDate: anchor.addingTimeInterval(offset))
      newAlarms.append(earlyAlarm)
    }

    ekReminder.alarms = newAlarms
  }
}
