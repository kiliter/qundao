import AppKit
import Foundation
import Observation
import QundaoCore

@MainActor
@Observable
final class MailStore {
  private enum DefaultsKeys {
    static let realtimeEnabled = "cn.kiliter.qundao.mail.realtimeEnabled"
    static let pollIntervalSeconds = "cn.kiliter.qundao.mail.pollIntervalSeconds"
    static let selectedAccounts = "cn.kiliter.qundao.mail.selectedAccounts"
    static let customSystemPrompt = "cn.kiliter.qundao.mail.customSystemPrompt"
  }

  private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    var hasActiveTask: Bool {
      lock.withLock { task != nil }
    }

    func replace(with newTask: Task<Void, Never>?) {
      let old: Task<Void, Never>? = lock.withLock {
        let previous = task
        task = newTask
        return previous
      }
      old?.cancel()
    }

    func cancel() {
      replace(with: nil)
    }
  }

  private final class WorkspaceObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private var tokens: [NSObjectProtocol] = []

    func replace(with newTokens: [NSObjectProtocol]) {
      let old: [NSObjectProtocol] = lock.withLock {
        let previous = tokens
        tokens = newTokens
        return previous
      }
      let center = NSWorkspace.shared.notificationCenter
      for token in old {
        center.removeObserver(token)
      }
    }

    func removeAll() {
      replace(with: [])
    }
  }

  // MARK: - Injectable Dependencies

  let persistence: MailPersistence
  let source: MailSourceProtocol
  let modelConfigProvider: () -> (key: String, baseURL: String, model: CatalogModel, reasoning: String)
  let urlSession: URLSession
  let trace: ((DiagnosticRecord) -> Void)?
  let onFailure: ((String) -> Void)?
  let userDefaults: UserDefaults
  var mailOpener: ((URL) -> Void)?

  // MARK: - Observable State (Strict 3-State Lifecycle & Single-Pass Derived Caches)

  private(set) var records: [MailRecord] = []
  /// 每次 `records` 增删或状态流转时递增，供视图层轻量订阅，避免全表拼接字符串比较。
  private(set) var recordsRevision: Int = 0

  /// 当前仍展示在顶部刘海中的新邮件（应用内生命周期属于 `.deferred` 且 `dismissedFromNotch == false`）。
  private(set) var notchMails: [MailRecord] = []

  /// 状态 1：暂不处理（包含刘海待决策新邮件、从刘海收起的邮件及近 N 天去重拉取的邮件）。
  private(set) var deferredMails: [MailRecord] = []

  /// 状态 2：已添加待办事项（至少存在一条有效关联的本机提醒事项）。
  private(set) var addedMails: [MailRecord] = []

  /// 状态 3：已忽略（无关联提醒事项且用户明确设为忽略）。
  private(set) var ignoredMails: [MailRecord] = []

  var realtimeEnabled: Bool {
    didSet {
      guard oldValue != realtimeEnabled else { return }
      userDefaults.set(realtimeEnabled, forKey: DefaultsKeys.realtimeEnabled)
      if !realtimeEnabled {
        mailIssue = nil
      }
      notifyMailHealth()
      if isPollingLoopActive {
        restartPollingLoop()
      }
    }
  }

  var pollIntervalSeconds: Int {
    didSet {
      let clamped = Self.clampPollInterval(pollIntervalSeconds)
      if pollIntervalSeconds != clamped {
        pollIntervalSeconds = clamped
        return
      }
      guard oldValue != pollIntervalSeconds else { return }
      userDefaults.set(pollIntervalSeconds, forKey: DefaultsKeys.pollIntervalSeconds)
      if isPollingLoopActive {
        restartPollingLoop()
      }
    }
  }

  var selectedAccounts: Set<String> {
    didSet {
      guard oldValue != selectedAccounts else { return }
      userDefaults.set(Array(selectedAccounts).sorted(), forKey: DefaultsKeys.selectedAccounts)
    }
  }

  private(set) var availableAccounts: [String] = []

  var customSystemPrompt: String {
    didSet {
      guard oldValue != customSystemPrompt else { return }
      userDefaults.set(customSystemPrompt, forKey: DefaultsKeys.customSystemPrompt)
    }
  }

  // MARK: - Apple Mail Active Liveness Probe State

  private(set) var isMailAppRunning: Bool = false
  private(set) var mailIssue: UpstreamIssue?
  private(set) var isProbingMail: Bool = false
  @ObservationIgnored var onMailHealthChanged: ((UpstreamIssue?, Bool) -> Void)?

  // MARK: - Scan & Selection State

  private(set) var isScanning: Bool = false
  private(set) var scanProgress: Double = 0
  private(set) var scanStatusText: String = ""
  var lastError: String?
  var onNewNotchMail: (() -> Void)?
  var selectedMailID: String?

  @ObservationIgnored private let pollingTaskBox = TaskBox()
  @ObservationIgnored private let probeTaskBox = TaskBox()
  @ObservationIgnored private let workspaceObservers = WorkspaceObserverBox()
  @ObservationIgnored private var isPollingLoopActive = false
  @ObservationIgnored private var isPollingInFlight = false
  @ObservationIgnored private var pollCompletionWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  @ObservationIgnored private var inFlightReminderAddMailIDs: Set<String> = []
  /// 内存增量去重键集合（与本地数据库同步），消除每轮轮询主线程查询 SQLite `processedMessageIDs()`。
  @ObservationIgnored private var knownMailKeys: Set<String> = []
  @ObservationIgnored private let maxAnalyzeConcurrency = 2
  @ObservationIgnored private let activeProbeIntervalNanoseconds: UInt64 = 15_000_000_000

  init(
    persistence: MailPersistence,
    source: MailSourceProtocol = AppleMailScriptSource(),
    modelConfigProvider: @escaping () -> (key: String, baseURL: String, model: CatalogModel, reasoning: String),
    urlSession: URLSession = .shared,
    trace: ((DiagnosticRecord) -> Void)? = nil,
    onFailure: ((String) -> Void)? = nil,
    userDefaults: UserDefaults = .standard,
    mailOpener: ((URL) -> Void)? = { NSWorkspace.shared.open($0) }
  ) {
    self.persistence = persistence
    self.source = source
    self.modelConfigProvider = modelConfigProvider
    self.urlSession = urlSession
    self.trace = trace
    self.onFailure = onFailure
    self.userDefaults = userDefaults
    self.mailOpener = mailOpener

    self.realtimeEnabled = (userDefaults.object(forKey: DefaultsKeys.realtimeEnabled) as? Bool) ?? true
    let savedInterval = (userDefaults.object(forKey: DefaultsKeys.pollIntervalSeconds) as? Int) ?? 45
    self.pollIntervalSeconds = Self.clampPollInterval(savedInterval)
    self.selectedAccounts = Set(userDefaults.stringArray(forKey: DefaultsKeys.selectedAccounts) ?? [])
    self.customSystemPrompt = userDefaults.string(forKey: DefaultsKeys.customSystemPrompt) ?? ""

    loadFromDisk()
  }

  deinit {
    pollingTaskBox.cancel()
    probeTaskBox.cancel()
    workspaceObservers.removeAll()
  }

  private static func clampPollInterval(_ value: Int) -> Int {
    min(300, max(15, value))
  }

  // MARK: - Persistence & Accounts

  func loadFromDisk() {
    isMailAppRunning = source.isMailAppRunning()
    do {
      var loaded = try persistence.loadAll()
      var normalizedChanges: [MailRecord] = []
      for idx in loaded.indices {
        let before = loaded[idx]
        Self.enforceLocalRecordInvariant(&loaded[idx])
        if loaded[idx] != before {
          normalizedChanges.append(loaded[idx])
        }
      }
      if !normalizedChanges.isEmpty {
        try? persistence.upsertBatch(normalizedChanges)
      }
      knownMailKeys.removeAll(keepingCapacity: true)
      applySortedRecords(loaded)
    } catch {
      reportError("读取本地邮件待办记录失败：\(error.localizedDescription)", notifyFailure: false)
    }
  }

  func refreshAccounts() async {
    await probeMailNow()
    mergeAccountsFromRecords()
  }

  private func mergeAccountsFromRecords(_ extraAccounts: [String] = []) {
    var known = availableAccounts
    var seen = Set(known)
    for name in extraAccounts where !name.isEmpty && seen.insert(name).inserted {
      known.append(name)
    }
    for rec in records where !rec.accountName.isEmpty && seen.insert(rec.accountName).inserted {
      known.append(rec.accountName)
    }
    if availableAccounts != known {
      availableAccounts = known
    }
  }

  // MARK: - Apple Mail Active Liveness Probe & Reconnect

  func probeMailNow() async {
    guard !isProbingMail else { return }
    isProbingMail = true
    notifyMailHealth()
    defer {
      isProbingMail = false
      notifyMailHealth()
    }

    let result = await source.probe()
    applyProbeResult(result)
  }

  func launchMailAndReconnect() async {
    guard !isProbingMail else { return }
    isProbingMail = true
    notifyMailHealth()

    let launched = await source.launchMailApp()
    if launched {
      for _ in 0..<5 {
        if source.isMailAppRunning() { break }
        try? await Task.sleep(nanoseconds: 200_000_000)
      }
      if source.isMailAppRunning() {
        try? await Task.sleep(nanoseconds: 120_000_000)
      }
    }

    let probeResult = await source.probe()
    applyProbeResult(probeResult)
    isProbingMail = false
    notifyMailHealth()

    if mailIssue == nil {
      await pollOnce()
    }
  }

  private func applyProbeResult(_ result: AppleMailProbeResult) {
    switch result {
    case .runningAndAuthorized(let accounts):
      isMailAppRunning = true
      mergeAccountsFromRecords(accounts)
      mailIssue = nil
    case .notRunning:
      isMailAppRunning = false
      mailIssue = Self.makeNotRunningIssue()
    case .permissionDenied(let detail):
      isMailAppRunning = source.isMailAppRunning()
      let reason = detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? "未获得控制 Apple「邮件」的自动化权限，请在「系统设置 → 隐私与安全性 → 自动化」中允许群岛访问邮件。"
        : detail
      mailIssue = UpstreamIssue(kind: .mail, shortStatus: "未授权", reason: reason)
    case .probeFailed(let detail):
      isMailAppRunning = source.isMailAppRunning()
      let reason = detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? "探测 Apple「邮件」响应失败，请检查邮件应用是否无响应。"
        : detail
      mailIssue = UpstreamIssue(kind: .mail, shortStatus: "探活失败", reason: reason)
    }
    syncRecoveryProbeLoop()
  }

  private func updateMailIssue(_ issue: UpstreamIssue?) {
    let changed = mailIssue != issue
    if changed {
      mailIssue = issue
    }
    syncRecoveryProbeLoop()
    if changed {
      notifyMailHealth()
    }
  }

  private func notifyMailHealth() {
    onMailHealthChanged?(mailIssue, isProbingMail)
  }

  private static func makeNotRunningIssue() -> UpstreamIssue {
    UpstreamIssue(
      kind: .mail,
      shortStatus: "未运行",
      reason: "Apple「邮件」尚未打开，无法实时读取收件箱新邮件。"
    )
  }

  // MARK: - Realtime Background Polling & Workspace Watchers

  func startRealtimePolling() {
    isPollingLoopActive = true
    installWorkspaceObservers()
    restartPollingLoop()
  }

  func stopRealtimePolling() {
    isPollingLoopActive = false
    pollingTaskBox.cancel()
    probeTaskBox.cancel()
    workspaceObservers.removeAll()
  }

  private func installWorkspaceObservers() {
    let center = NSWorkspace.shared.notificationCenter
    let launchToken = center.addObserver(
      forName: NSWorkspace.didLaunchApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == "com.apple.mail" else { return }
      Task { @MainActor [weak self] in
        guard let self, self.isPollingLoopActive else { return }
        await self.probeMailNow()
        if self.realtimeEnabled && self.mailIssue == nil {
          await self.pollOnce()
        }
      }
    }

    let terminateToken = center.addObserver(
      forName: NSWorkspace.didTerminateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
            app.bundleIdentifier == "com.apple.mail" else { return }
      Task { @MainActor [weak self] in
        guard let self, self.isPollingLoopActive else { return }
        self.isMailAppRunning = false
        self.updateMailIssue(Self.makeNotRunningIssue())
      }
    }

    workspaceObservers.replace(with: [launchToken, terminateToken])
  }

  private func restartPollingLoop() {
    guard isPollingLoopActive, realtimeEnabled else {
      pollingTaskBox.cancel()
      probeTaskBox.cancel()
      return
    }

    let intervalSeconds = Self.clampPollInterval(pollIntervalSeconds)
    let pollTask = Task { @MainActor [weak self] in
      guard let self else { return }
      await self.pollOnce()
      while !Task.isCancelled {
        do {
          try await Task.sleep(nanoseconds: UInt64(intervalSeconds) * 1_000_000_000)
        } catch {
          break
        }
        guard !Task.isCancelled, self.isPollingLoopActive, self.realtimeEnabled else { break }
        await self.pollOnce()
      }
    }
    pollingTaskBox.replace(with: pollTask)
    syncRecoveryProbeLoop()
  }

  /// 仅当 Mail 正在运行且存在异常（如 `-1743` 未授权或探活失败等待恢复）时运行 15s 恢复探活；
  /// 正常态（已由 `pollTask` 覆盖）与未运行态（已由 `NSWorkspace` 启停通知覆盖）停掉探活子进程，消除永久 fork 风暴。
  private func syncRecoveryProbeLoop() {
    let needsRecoveryProbe = isPollingLoopActive && realtimeEnabled && isMailAppRunning && mailIssue != nil
    guard needsRecoveryProbe else {
      probeTaskBox.cancel()
      return
    }
    guard !probeTaskBox.hasActiveTask else { return }

    let probeInterval = activeProbeIntervalNanoseconds
    let probeTask = Task { @MainActor [weak self] in
      guard let self else { return }
      while !Task.isCancelled {
        do {
          try await Task.sleep(nanoseconds: probeInterval)
        } catch {
          break
        }
        guard !Task.isCancelled,
              self.isPollingLoopActive,
              self.realtimeEnabled,
              self.isMailAppRunning,
              self.mailIssue != nil else {
          break
        }
        await self.probeMailNow()
        if self.mailIssue == nil && self.realtimeEnabled {
          await self.pollOnce()
          break
        }
      }
      self.probeTaskBox.cancel()
    }
    probeTaskBox.replace(with: probeTask)
  }

  /// 单次后台增量轮询：若 Mail.app 未运行则主动上报 `.mail` 未运行告警并静默退出，绝不自动拉起 Mail.app。
  func pollOnce() async {
    guard !isPollingInFlight, !isScanning else { return }
    isPollingInFlight = true
    defer {
      isPollingInFlight = false
      if !pollCompletionWaiters.isEmpty {
        let waiters = Array(pollCompletionWaiters.values)
        pollCompletionWaiters.removeAll()
        for waiter in waiters {
          waiter.resume()
        }
      }
    }

    let running = source.isMailAppRunning()
    isMailAppRunning = running
    guard running else {
      updateMailIssue(Self.makeNotRunningIssue())
      return
    }

    let cutoff = Date().addingTimeInterval(-24 * 3600)
    let headers: [MailHeaderItem]
    do {
      headers = try await source.fetchRecentHeaders(
        since: cutoff,
        maxCount: 30,
        accountFilter: selectedAccounts
      )
      updateMailIssue(nil)
    } catch is CancellationError {
      return
    } catch {
      applyProbeResult(AppleMailScriptSource.classifyProbeError(error))
      notifyMailHealth()
      reportError(error.localizedDescription, notifyFailure: false)
      return
    }

    let pendingHeaders = filterUnprocessedHeaders(headers)
    guard !pendingHeaders.isEmpty else { return }

    let config = modelConfigProvider()
    let trimmedKey = config.key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedKey.isEmpty else {
      reportError("未配置模型 API 密钥，请在「连接与模型」中填写密钥以启用新邮件内容摘要", notifyFailure: false)
      return
    }

    let outcome = await analyzeHeadersBounded(
      pendingHeaders,
      config: config,
      isRealtime: true,
      onStepProgress: nil
    )

    if let firstErr = outcome.errors.first {
      reportError(firstErr, notifyFailure: true)
    } else if !outcome.records.isEmpty {
      lastError = nil
    }

    guard !outcome.records.isEmpty else { return }

    let nonExistingRecords = filterRecordsNotYetPresent(outcome.records)
    guard !nonExistingRecords.isEmpty else { return }

    do {
      try persistence.upsertBatch(nonExistingRecords)
      mergeNewRecords(nonExistingRecords, preferSelectFirst: false)
      if nonExistingRecords.contains(where: \.isVisibleInNotch) {
        onNewNotchMail?()
      }
    } catch {
      reportError("保存新邮件摘要结果失败：\(error.localizedDescription)", notifyFailure: false)
    }
  }

  // MARK: - Manual Recent-N-Days Batch Scan

  /// 手动拉取近 N 天（1...90）邮件并去重生成纯内容摘要：结果统一归入 `暂不处理`（`dismissedFromNotch = true`），不冲爆刘海。
  func scanRecentDays(_ days: Int) async {
    guard !isScanning else { return }
    let clampedDays = min(90, max(1, days))

    isScanning = true
    scanProgress = 0.04
    scanStatusText = isPollingInFlight
      ? "正在等待当前后台增量同步完成…"
      : "正在从 Apple Mail 读取近 \(clampedDays) 天邮件列表…"
    lastError = nil
    defer { isScanning = false }

    if isPollingInFlight {
      let waiterID = UUID()
      await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          if Task.isCancelled || !self.isPollingInFlight {
            continuation.resume()
          } else {
            self.pollCompletionWaiters[waiterID] = continuation
          }
        }
      } onCancel: {
        Task { @MainActor [weak self] in
          if let cont = self?.pollCompletionWaiters.removeValue(forKey: waiterID) {
            cont.resume()
          }
        }
      }
      if Task.isCancelled {
        scanStatusText = "已取消邮件读取"
        return
      }
    }

    scanProgress = 0.06
    scanStatusText = "正在从 Apple Mail 读取近 \(clampedDays) 天邮件列表…"

    let running = source.isMailAppRunning()
    isMailAppRunning = running
    if !running {
      updateMailIssue(Self.makeNotRunningIssue())
    }

    let cutoff = Date().addingTimeInterval(-TimeInterval(clampedDays) * 86_400)
    let headers: [MailHeaderItem]
    do {
      headers = try await source.fetchRecentHeaders(
        since: cutoff,
        maxCount: 200,
        accountFilter: selectedAccounts
      )
      if source.isMailAppRunning() {
        isMailAppRunning = true
        updateMailIssue(nil)
      }
    } catch is CancellationError {
      scanStatusText = "已取消邮件读取"
      return
    } catch {
      scanProgress = 0
      scanStatusText = "读取 Apple Mail 失败"
      applyProbeResult(AppleMailScriptSource.classifyProbeError(error))
      notifyMailHealth()
      reportError(error.localizedDescription, notifyFailure: false)
      return
    }

    scanProgress = 0.18
    let pendingHeaders = filterUnprocessedHeaders(headers)
    let skippedCount = max(0, headers.count - pendingHeaders.count)

    guard !pendingHeaders.isEmpty else {
      scanProgress = 1.0
      if headers.isEmpty {
        scanStatusText = "近 \(clampedDays) 天收件箱暂无邮件"
      } else {
        scanStatusText = "近 \(clampedDays) 天共 \(headers.count) 封邮件均已按 Message-ID 去重记录（跳过 \(skippedCount) 封）"
      }
      return
    }

    let config = modelConfigProvider()
    let trimmedKey = config.key.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedKey.isEmpty else {
      let message = "未配置模型 API 密钥，请在「连接与模型」中填写密钥后再执行邮件内容摘要"
      scanProgress = 0
      scanStatusText = message
      reportError(message, notifyFailure: false)
      return
    }

    let total = pendingHeaders.count
    scanProgress = 0.22
    scanStatusText = skippedCount > 0
      ? "已按 Message-ID 去重跳过 \(skippedCount) 封邮件，正在提炼 \(total) 封新邮件摘要（0/\(total)）…"
      : "正在提炼 \(total) 封邮件纯内容摘要（0/\(total)）…"

    let outcome = await analyzeHeadersBounded(
      pendingHeaders,
      config: config,
      isRealtime: false
    ) { [weak self] finishedCount in
      guard let self else { return }
      let ratio = Double(finishedCount) / Double(max(1, total))
      self.scanProgress = min(0.92, 0.22 + ratio * 0.70)
      self.scanStatusText = "正在提炼近 \(clampedDays) 天邮件内容摘要（\(finishedCount)/\(total)）…"
    }

    if let firstErr = outcome.errors.first {
      reportError(firstErr, notifyFailure: true)
    }

    guard !outcome.records.isEmpty else {
      scanProgress = 0
      scanStatusText = outcome.errors.first ?? "未能完成邮件内容摘要"
      return
    }

    let nonExistingRecords = filterRecordsNotYetPresent(outcome.records)
    guard !nonExistingRecords.isEmpty else {
      scanProgress = 1.0
      scanStatusText = "近 \(clampedDays) 天邮件已在同步中完成摘要去重"
      return
    }

    scanProgress = 0.96
    scanStatusText = "正在写入本地去重数据库（\(nonExistingRecords.count) 封）…"

    do {
      try persistence.upsertBatch(nonExistingRecords)
      if outcome.errors.isEmpty {
        lastError = nil
      }
      mergeNewRecords(nonExistingRecords, preferSelectFirst: true)
      scanProgress = 1.0
      scanStatusText = "摘要完成！新增 \(nonExistingRecords.count) 封邮件已归入「暂不处理」"
    } catch {
      scanProgress = 0
      scanStatusText = "保存邮件摘要失败"
      reportError("保存邮件摘要结果失败：\(error.localizedDescription)", notifyFailure: false)
    }
  }

  // MARK: - Strict 3-State Reconciliation & Actions

  /// 与 `RemindersStore` 双向 $O(1)$ 对账，彻底消除「暂不处理 + 已写入提醒」、「删除提醒后仍卡在已添加」以及「撤销删除后提醒重建却不恢复已添加」的状态分裂：
  /// - 仅在 `hasFullLoadSucceeded` 或提醒已在会话内显式删除时裁剪不存在的 ID（避免仅拉取未完成徽章时误删已完成提醒关联）；
  /// - 若存在带 `message://%3CMessage-ID%3E` 的存活提醒（如删除后点击 Toast「撤销」生成了新 `id`/`externalId`），自动反向认领并恢复 `.added`；
  /// - 不变量 1：只要任意 `todo.addedReminderID` 非空，状态唯一合法值必为 `.added` 且 `dismissedFromNotch = true`；
  /// - 不变量 2：当无任何有效 `addedReminderID` 且当前为 `.added`，自动退回 `.deferred`（暂不处理）。
  func reconcileWithReminders(_ remindersStore: RemindersStore) {
    let hasFullLoad = remindersStore.hasFullLoadSucceeded
    var updatedList = records
    var changedRecords: [MailRecord] = []

    for idx in updatedList.indices {
      var rec = updatedList[idx]
      let original = rec

      for tIdx in rec.todos.indices {
        if let rid = Self.nonEmptyOrNil(rec.todos[tIdx].addedReminderID),
           remindersStore.liveReminder(matchingIDOrExternalID: rid) == nil,
           (hasFullLoad || remindersStore.wasExplicitlyDeleted(rid))
        {
          rec.todos[tIdx].addedReminderID = nil
        }
      }

      let normMsgID = MailURLBuilder.normalizeMessageID(rec.messageID)
      if !normMsgID.isEmpty,
         let matchedReminder = remindersStore.liveMailReminder(forMessageID: normMsgID) {
        let matchedExt = Self.nonEmptyOrNil(matchedReminder.externalId)
        let alreadyLinked = rec.todos.contains { todo in
          guard let rid = Self.nonEmptyOrNil(todo.addedReminderID) else { return false }
          return rid == matchedReminder.id || (matchedExt != nil && rid == matchedExt)
        }
        if !alreadyLinked {
          let storedReminderID = matchedExt ?? matchedReminder.id
          if let unlinkedIdx = rec.todos.firstIndex(where: { Self.nonEmptyOrNil($0.addedReminderID) == nil }) {
            rec.todos[unlinkedIdx].addedReminderID = storedReminderID
            rec.todos[unlinkedIdx].targetCalendarID = matchedReminder.calendarId
          } else {
            let fallbackTitle = matchedReminder.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              ? (rec.subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "处理邮件待办事项" : rec.subject)
              : matchedReminder.title
            rec.todos.append(
              MailExtractedTodo(
                title: fallbackTitle,
                detail: rec.summary,
                dueDateISO: nil,
                dueTimeHHMM: nil,
                priority: matchedReminder.priority.mailPriorityString,
                targetCalendarID: matchedReminder.calendarId,
                addedReminderID: storedReminderID
              )
            )
          }
        }
      }

      Self.enforceLocalRecordInvariant(&rec)

      if rec != original {
        updatedList[idx] = rec
        changedRecords.append(rec)
      }
    }

    guard !changedRecords.isEmpty else { return }
    do {
      try persistence.upsertBatch(changedRecords)
      replaceRecords(updatedList)
    } catch {
      reportError("同步邮件三态一致性失败：\(error.localizedDescription)", notifyFailure: false)
    }
  }

  func addMailToReminders(
    mailID: String,
    specificTodoID: String? = nil,
    duePreset: ReminderDuePreset? = nil,
    customDueDate: Date? = nil,
    customHasTime: Bool? = nil,
    customHour: Int? = nil,
    customMinute: Int? = nil,
    targetCalendarID: String? = nil,
    remindersStore: RemindersStore
  ) async {
    guard !inFlightReminderAddMailIDs.contains(mailID) else { return }
    guard let initialIndex = records.firstIndex(where: { $0.id == mailID }) else { return }
    inFlightReminderAddMailIDs.insert(mailID)
    defer { inFlightReminderAddMailIDs.remove(mailID) }

    var record = records[initialIndex]

    if specificTodoID == nil {
      let hasUnaddedTodo = record.todos.contains { Self.nonEmptyOrNil($0.addedReminderID) == nil }
      if !hasUnaddedTodo {
        let fallbackTitle = record.subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          ? "处理邮件待办事项"
          : record.subject
        let fallbackDetail = record.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          ? record.subject
          : record.summary
        record.todos.append(
          MailExtractedTodo(
            title: fallbackTitle,
            detail: fallbackDetail,
            dueDateISO: nil,
            dueTimeHHMM: nil,
            priority: "medium",
            targetCalendarID: targetCalendarID ?? remindersStore.resolvedMailTargetCalendarID(explicit: nil),
            addedReminderID: nil
          )
        )
      }
    }

    let senderDisplay = Self.formatSenderDisplay(name: record.senderName, email: record.senderEmail)
    let deepLink = record.messageURLString
    var encounteredError: String?

    for idx in record.todos.indices {
      if let specificTodoID, record.todos[idx].id != specificTodoID {
        continue
      }
      if Self.nonEmptyOrNil(record.todos[idx].addedReminderID) != nil {
        continue
      }

      let todo = record.todos[idx]
      let title = todo.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? record.subject
        : todo.title.trimmingCharacters(in: .whitespacesAndNewlines)
      let summaryDetail = todo.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? record.summary
        : todo.detail
      let explicitCal = Self.nonEmptyOrNil(targetCalendarID) ?? Self.nonEmptyOrNil(todo.targetCalendarID)
      let resolvedCalID = remindersStore.resolvedMailTargetCalendarID(explicit: explicitCal)

      let inferred = ReminderTimeInferrer.infer(
        dueDateISO: todo.dueDateISO,
        dueTimeHHMM: todo.dueTimeHHMM,
        fallbackTexts: [title, summaryDetail, record.subject, record.summary],
        referenceDate: record.receivedAt
      )

      do {
        let created = try await remindersStore.createReminderFromMail(
          title: title,
          summaryDetail: summaryDetail,
          senderDisplay: senderDisplay,
          originalSubject: record.subject,
          messageURLString: deepLink,
          dueDateISO: inferred?.dueDateISO,
          dueTimeHHMM: inferred?.dueTimeHHMM,
          priorityString: todo.priority,
          targetCalendarID: resolvedCalID,
          duePreset: customDueDate == nil ? duePreset : nil,
          explicitDueDate: customDueDate,
          explicitHasTime: customHasTime,
          explicitHour: customHour,
          explicitMinute: customMinute
        )
        let storedReminderID = (created.externalId?.isEmpty == false) ? created.externalId! : created.id
        record.todos[idx].addedReminderID = storedReminderID
        record.todos[idx].targetCalendarID = created.calendarId
      } catch {
        encounteredError = error.localizedDescription
        break
      }
    }

    Self.enforceLocalRecordInvariant(&record)
    persistSingleRecordUpdate(record)

    if let encounteredError {
      reportError("写入系统提醒事项失败：\(encounteredError)", notifyFailure: false)
    } else {
      lastError = nil
    }
  }

  /// 撤销该邮件已关联的全部提醒事项，并原子退回 `暂不处理`（`.deferred`）。
  func revokeMailTodosAndReturnToDeferred(
    mailID: String,
    remindersStore: RemindersStore
  ) async {
    guard !inFlightReminderAddMailIDs.contains(mailID) else { return }
    guard let initialIndex = records.firstIndex(where: { $0.id == mailID }) else { return }
    inFlightReminderAddMailIDs.insert(mailID)
    defer { inFlightReminderAddMailIDs.remove(mailID) }

    let reminderKeys = records[initialIndex].todos.compactMap { Self.nonEmptyOrNil($0.addedReminderID) }
    for key in reminderKeys {
      await remindersStore.deleteReminderIfPresent(matchingIDOrExternalID: key)
    }

    guard let currentIndex = records.firstIndex(where: { $0.id == mailID }) else { return }
    var record = records[currentIndex]
    for idx in record.todos.indices {
      record.todos[idx].addedReminderID = nil
    }
    record.lifecycleState = .deferred
    record.dismissedFromNotch = true
    persistSingleRecordUpdate(record)
  }

  func deferMail(_ mailID: String) {
    guard let idx = records.firstIndex(where: { $0.id == mailID }) else { return }
    var record = records[idx]
    let original = record
    record.dismissedFromNotch = true
    if !Self.hasAnyLinkedReminder(record) {
      record.lifecycleState = .deferred
    }
    Self.enforceLocalRecordInvariant(&record)
    guard record != original else { return }
    persistSingleRecordUpdate(record)
  }

  func ignoreMail(_ mailID: String) {
    guard let idx = records.firstIndex(where: { $0.id == mailID }) else { return }
    var record = records[idx]
    let original = record
    // 严格三态不变量：已关联待办事项的邮件禁止直接设为已忽略，须先撤销待办
    if Self.hasAnyLinkedReminder(record) {
      Self.enforceLocalRecordInvariant(&record)
      if record != original {
        persistSingleRecordUpdate(record)
      }
      return
    }
    record.lifecycleState = .ignored
    record.dismissedFromNotch = true
    guard record != original else { return }
    persistSingleRecordUpdate(record)
  }

  func restoreMail(_ mailID: String) {
    deferMail(mailID)
  }

  func updateTodo(mailID: String, todo: MailExtractedTodo) {
    guard let rIdx = records.firstIndex(where: { $0.id == mailID }) else { return }
    var record = records[rIdx]
    guard let tIdx = record.todos.firstIndex(where: { $0.id == todo.id }) else { return }
    record.todos[tIdx] = todo
    Self.enforceLocalRecordInvariant(&record)
    persistSingleRecordUpdate(record)
  }

  @discardableResult
  func appendManualTodo(mailID: String, defaultCalendarID: String?) -> MailExtractedTodo? {
    guard let rIdx = records.firstIndex(where: { $0.id == mailID }) else { return nil }
    var record = records[rIdx]
    let manualTodo = MailExtractedTodo(
      title: record.subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "跟进邮件事项" : record.subject,
      detail: record.summary,
      dueDateISO: nil,
      dueTimeHHMM: nil,
      priority: "medium",
      targetCalendarID: defaultCalendarID,
      addedReminderID: nil
    )
    record.todos.append(manualTodo)
    Self.enforceLocalRecordInvariant(&record)
    persistSingleRecordUpdate(record)
    return manualTodo
  }

  func openOriginalMail(_ record: MailRecord) {
    guard let url = MailURLBuilder.buildURL(messageID: record.messageID) else { return }
    mailOpener?(url)
  }

  // MARK: - Invariant & Single-Pass Derived State Helpers

  static func hasAnyLinkedReminder(_ record: MailRecord) -> Bool {
    record.todos.contains { nonEmptyOrNil($0.addedReminderID) != nil }
  }

  private static func enforceLocalRecordInvariant(_ record: inout MailRecord) {
    if hasAnyLinkedReminder(record) {
      record.lifecycleState = .added
      record.dismissedFromNotch = true
    } else if record.lifecycleState == .added {
      record.lifecycleState = .deferred
      record.dismissedFromNotch = true
    } else if record.lifecycleState == .ignored {
      record.dismissedFromNotch = true
    }
  }

  private func registerKnownKeys(for record: MailRecord) {
    knownMailKeys.insert(record.id)
    let raw = record.messageID.trimmingCharacters(in: .whitespacesAndNewlines)
    if !raw.isEmpty {
      knownMailKeys.insert(raw)
    }
    let norm = MailURLBuilder.normalizeMessageID(record.messageID)
    if !norm.isEmpty {
      knownMailKeys.insert(norm)
      knownMailKeys.insert("<\(norm)>")
      knownMailKeys.insert("\(record.accountName)|\(norm)")
    }
  }

  private func replaceRecords(_ updated: [MailRecord]) {
    let listChanged = records != updated
    if listChanged {
      records = updated
      recordsRevision &+= 1
    }

    var nextNotch: [MailRecord] = []
    var nextDeferred: [MailRecord] = []
    var nextAdded: [MailRecord] = []
    var nextIgnored: [MailRecord] = []
    nextDeferred.reserveCapacity(updated.count)

    for rec in updated {
      registerKnownKeys(for: rec)
      switch rec.lifecycleState {
      case .deferred:
        nextDeferred.append(rec)
        if !rec.dismissedFromNotch {
          nextNotch.append(rec)
        }
      case .added:
        nextAdded.append(rec)
      case .ignored:
        nextIgnored.append(rec)
      }
    }

    if notchMails != nextNotch { notchMails = nextNotch }
    if deferredMails != nextDeferred { deferredMails = nextDeferred }
    if addedMails != nextAdded { addedMails = nextAdded }
    if ignoredMails != nextIgnored { ignoredMails = nextIgnored }
  }

  private func persistSingleRecordUpdate(_ record: MailRecord) {
    do {
      try persistence.upsert(record)
      if let idx = records.firstIndex(where: { $0.id == record.id }) {
        var updated = records
        updated[idx] = record
        replaceRecords(updated)
      } else {
        var updated = records
        updated.append(record)
        applySortedRecords(updated)
      }
    } catch {
      reportError("保存邮件状态失败：\(error.localizedDescription)", notifyFailure: false)
    }
  }

  private func applySortedRecords(_ list: [MailRecord], preferSelectID: String? = nil) {
    let sorted = list.sorted { lhs, rhs in
      if lhs.receivedAt != rhs.receivedAt {
        return lhs.receivedAt > rhs.receivedAt
      }
      return lhs.id < rhs.id
    }
    replaceRecords(sorted)
    mergeAccountsFromRecords()

    if let preferSelectID, sorted.contains(where: { $0.id == preferSelectID }) {
      selectedMailID = preferSelectID
    } else if selectedMailID == nil || !sorted.contains(where: { $0.id == selectedMailID }) {
      selectedMailID = deferredMails.first?.id ?? addedMails.first?.id ?? sorted.first?.id
    }
  }

  private func isAlreadyKnown(messageID: String, accountName: String, recordID: String? = nil) -> Bool {
    if let recordID, knownMailKeys.contains(recordID) {
      return true
    }
    let norm = MailURLBuilder.normalizeMessageID(messageID)
    guard !norm.isEmpty else { return true }
    if knownMailKeys.contains(norm) {
      return true
    }
    return knownMailKeys.contains("\(accountName)|\(norm)")
  }

  private func filterRecordsNotYetPresent(_ incoming: [MailRecord]) -> [MailRecord] {
    var seenInBatch = Set<String>()
    return incoming.filter { item in
      guard !isAlreadyKnown(messageID: item.messageID, accountName: item.accountName, recordID: item.id) else {
        return false
      }
      let norm = MailURLBuilder.normalizeMessageID(item.messageID)
      return seenInBatch.insert("\(item.accountName)|\(norm)").inserted
    }
  }

  private func mergeNewRecords(_ incoming: [MailRecord], preferSelectFirst: Bool) {
    var byID: [String: MailRecord] = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
    for item in incoming where byID[item.id] == nil {
      byID[item.id] = item
    }
    let preferred = preferSelectFirst ? incoming.first?.id : nil
    applySortedRecords(Array(byID.values), preferSelectID: preferred)
  }

  private func filterUnprocessedHeaders(_ headers: [MailHeaderItem]) -> [MailHeaderItem] {
    var seenInBatch = Set<String>()
    var pending: [MailHeaderItem] = []

    for header in headers {
      if !selectedAccounts.isEmpty && !header.accountName.isEmpty && !selectedAccounts.contains(header.accountName) {
        continue
      }
      let normID = MailURLBuilder.normalizeMessageID(header.messageID)
      guard !normID.isEmpty else { continue }
      if isAlreadyKnown(messageID: normID, accountName: header.accountName) {
        continue
      }
      let compositeKey = "\(header.accountName)|\(normID)"
      guard seenInBatch.insert(compositeKey).inserted else { continue }
      pending.append(header)
    }
    return pending
  }

  private func analyzeHeadersBounded(
    _ headers: [MailHeaderItem],
    config: (key: String, baseURL: String, model: CatalogModel, reasoning: String),
    isRealtime: Bool,
    onStepProgress: ((Int) -> Void)?
  ) async -> (records: [MailRecord], errors: [String]) {
    let concurrency = max(1, min(maxAnalyzeConcurrency, headers.count))
    let promptTrimmed = customSystemPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    let effectivePrompt: String? = promptTrimmed.isEmpty ? nil : promptTrimmed
    let sourceRef = source
    let sessionRef = urlSession
    let sendableTrace = makeSendableTrace()

    var nextIndex = 0
    var completedCount = 0
    var indexedRecords: [(Int, MailRecord)] = []
    var errors: [String] = []

    await withTaskGroup(of: (Int, Result<MailRecord, Error>).self) { group in
      while nextIndex < concurrency {
        let idx = nextIndex
        let header = headers[idx]
        nextIndex += 1
        group.addTask {
          let result = await Self.analyzeSingleHeaderOffMain(
            header,
            source: sourceRef,
            key: config.key,
            baseURL: config.baseURL,
            model: config.model,
            reasoning: config.reasoning,
            systemPrompt: effectivePrompt,
            session: sessionRef,
            trace: sendableTrace,
            isRealtime: isRealtime
          )
          return (idx, result)
        }
      }

      while let (idx, result) = await group.next() {
        completedCount += 1
        switch result {
        case .success(let record):
          indexedRecords.append((idx, record))
        case .failure(let error):
          if !(error is CancellationError) {
            errors.append(error.localizedDescription)
          }
        }
        onStepProgress?(completedCount)

        if nextIndex < headers.count && !Task.isCancelled {
          let nextIdx = nextIndex
          let header = headers[nextIdx]
          nextIndex += 1
          group.addTask {
            let nextResult = await Self.analyzeSingleHeaderOffMain(
              header,
              source: sourceRef,
              key: config.key,
              baseURL: config.baseURL,
              model: config.model,
              reasoning: config.reasoning,
              systemPrompt: effectivePrompt,
              session: sessionRef,
              trace: sendableTrace,
              isRealtime: isRealtime
            )
            return (nextIdx, nextResult)
          }
        }
      }
    }

    let orderedRecords = indexedRecords
      .sorted { $0.0 < $1.0 }
      .map(\.1)
    return (orderedRecords, errors)
  }

  private func makeSendableTrace() -> (@Sendable (DiagnosticRecord) -> Void)? {
    guard trace != nil else { return nil }
    let callback: @Sendable (DiagnosticRecord) -> Void = { [weak self] record in
      Task { @MainActor [weak self] in
        guard let self else { return }
        self.trace?(record)
      }
    }
    return callback
  }

  /// 在后台并发任务中执行正文读取、正则清洗与 OpenAI Responses 请求，彻底释放 `@MainActor` 主线程。
  nonisolated private static func analyzeSingleHeaderOffMain(
    _ header: MailHeaderItem,
    source: MailSourceProtocol,
    key: String,
    baseURL: String,
    model: CatalogModel,
    reasoning: String,
    systemPrompt: String?,
    session: URLSession,
    trace: (@Sendable (DiagnosticRecord) -> Void)?,
    isRealtime: Bool
  ) async -> Result<MailRecord, Error> {
    do {
      let rawBody = try await source.fetchMessageContent(
        messageID: header.messageID,
        accountName: header.accountName,
        mailboxName: header.mailboxName
      )
      let cleanedBody = MailContentCleaner.clean(rawBody)
      let rawMessage = RawMailMessage(
        messageID: header.messageID,
        accountName: header.accountName,
        mailboxName: header.mailboxName,
        senderName: header.senderName,
        senderEmail: header.senderEmail,
        subject: header.subject,
        receivedAt: header.receivedAt,
        content: cleanedBody
      )
      let client = MailAnalyzerClient(
        key: key,
        baseURL: baseURL,
        systemPrompt: systemPrompt,
        session: session,
        trace: trace
      )
      let output = try await client.analyze(
        mail: rawMessage,
        model: model,
        reasoning: reasoning,
        now: Date(),
        alreadyCleaned: true
      )
      let summaryText = output.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        ? header.subject
        : output.summary
      let showInNotch = isRealtime && output.shouldPushToNotch

      let record = MailRecord(
        messageID: MailURLBuilder.normalizeMessageID(header.messageID),
        accountName: header.accountName,
        mailboxName: header.mailboxName,
        senderName: header.senderName,
        senderEmail: header.senderEmail,
        subject: header.subject,
        receivedAt: header.receivedAt,
        bodyText: cleanedBody,
        category: "",
        summary: summaryText,
        lifecycleState: .deferred,
        dismissedFromNotch: !showInNotch,
        todos: output.todos,
        analyzedAt: Date()
      )
      return .success(record)
    } catch {
      return .failure(error)
    }
  }

  private func reportError(_ message: String, notifyFailure: Bool) {
    lastError = message
    if notifyFailure {
      onFailure?(message)
    }
  }

  private static func formatSenderDisplay(name: String, email: String) -> String {
    let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleanName.isEmpty && !cleanEmail.isEmpty && cleanName != cleanEmail {
      return "\(cleanName) <\(cleanEmail)>"
    }
    if !cleanName.isEmpty {
      return cleanName
    }
    return cleanEmail.isEmpty ? "未知发件人" : cleanEmail
  }

  private static func nonEmptyOrNil(_ value: String?) -> String? {
    guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
      return nil
    }
    return trimmed
  }
}
