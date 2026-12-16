import AppKit
import Foundation
import Observation
import QundaoCore
import UserNotifications

@MainActor @Observable final class AppStore {
  static let shared = AppStore()
  static let pinnedPulseFocusThreadID = "__qundao_pulse_focus__"

  /// 快照本身不参与观察：任何字段（检查点、缓冲、去重集合）变化都会触发整树刷新。
  /// 改为按界面实际使用的分片比较，只有对应分片真正变化才通知读取它的视图。
  @ObservationIgnored var snapshot = AppSnapshot() { didSet { snapshotChanged(from: oldValue) } }
  private(set) var groupsRevision: UInt64 = 0
  private(set) var digestsRevision: UInt64 = 0
  private(set) var attentionsRevision: UInt64 = 0
  private(set) var messagesRevision: UInt64 = 0
  private(set) var preferencesRevision: UInt64 = 0
  /// 凭据（`alphaToken` / `cpaKey` / `jevKey`）变更版本号；三个密钥属性 getter 自动登记该依赖，解决跨页密钥配置失步。
  private(set) var credentialsRevision: Int = 0

  /// 群聊摘要页分组结果缓存，键为是否只看相关。
  @ObservationIgnored var summaryThreadCache: [Bool: (account: String, synced: Bool, threads: [SummaryThread])] = [:]
  /// 待关注记录（含合并标签与群分组）在每次视图刷新与手表桥接读取时复用，按快照缓存，避免重复组装。
  @ObservationIgnored var attentionCache: (account: String, entries: [AttentionEntry], tags: [String: [Attention]], threads: [AttentionThread])?
  @ObservationIgnored var digestCache: (account: String, digests: [Digest])?
  @ObservationIgnored private var groupByIdCache: (revision: UInt64, map: [String: ChatGroup])?

  var accounts: [Account] = []
  var models: [CatalogModel] = []
  var page: Page = .attention
  var status = "尚未连接 Alpha"
  var streamStatus = "尚未启动"
  var error: String?
  var running = false
  var syncing = false
  var analyzing = false
  var lastSync: Date?
  var groupStatesLastSync: Date?
  /// 是否已至少同步过一次 Alpha 未读；只在首次同步时变化，避免每 5 秒刷新摘要列表。
  var groupStatesSynced = false
  var groupStatesError: String?
  var groupStatesRefreshing = false
  var lastAnalysis: Date?
  var detail: Attention?
  /// 刘海点击后主窗口需要关注页选中的群。
  var attentionGroupID: String?
  var summaryGroupID: String?
  var decisionStatus = "本地识别"
  var busy = false
  var loadingCredentials = false
  var queueDescription = "分析队列空闲"
  /// 刘海处理阶段概况；由工作循环与调度变化刷新，值不变不写。
  var activity = IslandActivity()
  /// 上游连接健康状态；仅在值真正变化时写入，避免无效视图刷新。
  var upstreamHealth = UpstreamHealth()

  @ObservationIgnored var summaryProgress: [String: SummaryProgress] = [:]
  /// 正在 Jev 判断的群 ID。
  @ObservationIgnored var jevJudging: String?
  @ObservationIgnored var attentionFlashAt: Date?
  @ObservationIgnored var onAttention: (() -> Void)?
  @ObservationIgnored var onAttentionFeedChanged: (() -> Void)?

  @ObservationIgnored private var _alphaToken = ""
  @ObservationIgnored private var _cpaKey = ""
  @ObservationIgnored private var _jevKey = ""

  var alphaToken: String {
    get { _ = credentialsRevision; return _alphaToken }
    set {
      guard _alphaToken != newValue else { return }
      _alphaToken = newValue
      credentialsRevision &+= 1
      configNeedsCheck = true
    }
  }

  var cpaKey: String {
    get { _ = credentialsRevision; return _cpaKey }
    set {
      guard _cpaKey != newValue else { return }
      _cpaKey = newValue
      credentialsRevision &+= 1
      configNeedsCheck = true
    }
  }

  var jevKey: String {
    get { _ = credentialsRevision; return _jevKey }
    set {
      guard _jevKey != newValue else { return }
      _jevKey = newValue
      credentialsRevision &+= 1
      configNeedsCheck = true
    }
  }

  @ObservationIgnored private var _jevMonitor: JevMonitor?
  @ObservationIgnored private weak var activeJevMonitor: JevMonitor?
  var jevMonitor: JevMonitor {
    get {
      if let existing = _jevMonitor { return existing }
      let created = JevMonitor(store: self)
      _jevMonitor = created
      activeJevMonitor = created
      return created
    }
    set {
      _jevMonitor = newValue
      activeJevMonitor = newValue
    }
  }

  func registerActiveJevMonitor(_ monitor: JevMonitor) {
    activeJevMonitor = monitor
  }

  @ObservationIgnored let disk: DiskStore
  @ObservationIgnored let log: EventLog
  @ObservationIgnored let urlSession: URLSession
  let remindersStore: RemindersStore
  let mailStore: MailStore
  let pulseAlertStore: PulseAlertStore
  @ObservationIgnored let semantic = SemanticFilter()

  @ObservationIgnored var alphaRESTFailure: (shortStatus: String, reason: String)?
  @ObservationIgnored var alphaSSEFailure: (shortStatus: String, reason: String)?
  @ObservationIgnored var lastSummaryFailedScope: String?
  @ObservationIgnored var alphaProbeTask: Task<Void, Never>?
  @ObservationIgnored var alphaProbeGeneration = UUID()
  @ObservationIgnored var manualProbeTask: Task<Void, Never>?
  @ObservationIgnored var manualProbeGeneration = UUID()
  @ObservationIgnored var suppressingGroupStateFailure = false
  @ObservationIgnored var groupStateLastLoadFailed = false
  @ObservationIgnored var alphaProbeIntervalNanoseconds: UInt64 = 15_000_000_000
  var isAlphaProbeLoopActive: Bool { alphaProbeTask != nil }

  @ObservationIgnored var pollTask: Task<Void, Never>?
  @ObservationIgnored var streamTask: Task<Void, Never>?
  @ObservationIgnored var worker: Task<Void, Never>?
  @ObservationIgnored var pendingRefresh: Task<Void, Never>?
  @ObservationIgnored var periodicTask: Task<Void, Never>?
  @ObservationIgnored var scanTask: Task<Void, Never>?
  @ObservationIgnored private(set) var persistenceHealthy = true
  @ObservationIgnored var generation = UUID()
  @ObservationIgnored var streamGeneration = UUID()
  @ObservationIgnored var groupRefreshTask: Task<Void, Never>?
  @ObservationIgnored var connectionRequest: UUID?
  @ObservationIgnored var syncRequest: UUID?
  @ObservationIgnored var catalogLoading = false
  @ObservationIgnored var catalogGeneration = UUID()
  @ObservationIgnored var periodicClock = PeriodicSummaryClock()

  /// 配置文件 ~/.config/qundao/config.toml 是密钥与模型/规则配置的唯一来源；
  /// 不存在时从旧版钥匙串一次性迁移，之后不再访问钥匙串，避免重签后反复弹出授权。
  @ObservationIgnored let configFile: AppConfigFile
  @ObservationIgnored var configWatcher: ConfigWatcher?
  /// 最近一次与文件一致的配置；按语义比较，避免改写用户手写的注释与格式。
  @ObservationIgnored var lastConfig: AppConfig?
  @ObservationIgnored var pendingSave: Task<Void, Never>?
  @ObservationIgnored var configNeedsCheck = true
  /// 跟踪最近一条 `snoozed` 提醒的到期时刻，无 snooze 条目时免去 200ms 循环全表扫描 `attentions`。
  @ObservationIgnored var snoozeScheduleDirty = true
  @ObservationIgnored var nextSnoozeWakeAt: Date?

  private func snapshotChanged(from old: AppSnapshot) {
    let groupsChanged = old.groups != snapshot.groups
    let digestsChanged = old.digests != snapshot.digests
    let attentionsChanged = old.attentions != snapshot.attentions
    let prefsChanged = old.preferences != snapshot.preferences
    let accountChanged = old.preferences.accountID != snapshot.preferences.accountID

    if groupsChanged {
      groupsRevision &+= 1
      groupByIdCache = nil
    }
    if digestsChanged {
      digestsRevision &+= 1
      digestCache = nil
    }
    if attentionsChanged {
      attentionsRevision &+= 1
      snoozeScheduleDirty = true
    }
    if old.messages != snapshot.messages {
      messagesRevision &+= 1
    }
    if prefsChanged {
      preferencesRevision &+= 1
      digestCache = nil
      configNeedsCheck = true
      pulseAlertStore.applyConfiguration(snapshot.preferences.pulseAlertConfiguration)
    }
    if accountChanged {
      snoozeScheduleDirty = true
    }
    if digestsChanged || attentionsChanged || accountChanged {
      attentionCache = nil
      onAttentionFeedChanged?()
    }
    if groupsChanged || digestsChanged || prefsChanged {
      summaryThreadCache = [:]
    }
    if old.decisionBatches != snapshot.decisionBatches {
      activeJevMonitor?.wake()
    }
  }

  /// 视图通过以下访问器读取快照内容，以便精确登记对应分片的观察依赖。
  var groups: [ChatGroup] { _ = groupsRevision; return snapshot.groups }
  var allDigests: [Digest] { _ = digestsRevision; return snapshot.digests }
  var allAttentions: [Attention] { _ = attentionsRevision; return snapshot.attentions }
  var cachedMessages: [Message] { _ = messagesRevision; return snapshot.messages }
  var preferences: Preferences { _ = preferencesRevision; return snapshot.preferences }
  var messageAdmission: MessageAdmission { MessageAdmission(account: preferences.accountID, groups: preferences.selectedGroups) }
  var activeAccount: Account? { accounts.first { $0.id == preferences.accountID } }

  var pending: [Attention] {
    let account = preferences.accountID
    return allAttentions.filter {
      $0.message.accountID == account && $0.status == "pending"
    }.sorted { $0.message.timestamp > $1.message.timestamp }
  }

  var digests: [Digest] {
    _ = digestsRevision
    let account = preferences.accountID
    if let cache = digestCache, cache.account == account { return cache.digests }
    let value = snapshot.digests.filter { $0.accountID == account }.sorted { $0.date > $1.date }
    digestCache = (account, value)
    return value
  }

  var relevantDigests: [Digest] { digests.filter(\.related) }
  var isQuiet: Bool { (preferences.dndUntil ?? .distantPast) > Date() }
  var configured: Bool { !alphaToken.isEmpty && !preferences.accountID.isEmpty }

  /// 按 `groupsRevision` 缓存 `[String: ChatGroup]` 的 $O(1)$ 查找，同时自动登记 `groupsRevision` 观察依赖。
  func group(for groupID: String) -> ChatGroup? {
    let rev = groupsRevision
    if let cache = groupByIdCache, cache.revision == rev {
      return cache.map[groupID]
    }
    let map = Dictionary(
      snapshot.groups.map { ($0.id, $0) },
      uniquingKeysWith: { _, last in last }
    )
    groupByIdCache = (rev, map)
    return map[groupID]
  }

  func groupUnreadCount(_ groupID: String) -> Int? {
    guard groupStatesSynced else { return nil }
    return group(for: groupID).map { max(0, $0.unread) }
  }

  @ObservationIgnored lazy var groupStates: GroupStateSynchronizer = {
    let synchronizer = GroupStateSynchronizer(account: preferences.accountID, cachedGroups: snapshot.groups,
      load: { [weak self] account in
        guard let self, self.preferences.accountID == account, !self.alphaToken.isEmpty else { throw CancellationError() }
        self.groupStateLastLoadFailed = false
        do {
          return try await AlphaClient(token: self.alphaToken, session: self.urlSession).groups(account: account)
        } catch {
          if !Self.isCancellation(error) {
            self.groupStateLastLoadFailed = true
          }
          throw error
        }
      })
    synchronizer.changed = { [weak self] state in
      guard let self, state.account == self.preferences.accountID else { return }
      let previousSync = self.groupStatesLastSync
      let previousError = self.groupStatesError
      let wasRefreshing = self.groupStatesRefreshing
      let groupsChanged = self.snapshot.groups != state.groups
      // 每 5 秒同步一次；值不变时不写，避免无谓地通知界面。
      if groupsChanged { self.snapshot.groups = state.groups }
      if previousSync != state.lastSync { self.groupStatesLastSync = state.lastSync }
      if self.groupStatesSynced != (state.lastSync != nil) { self.groupStatesSynced = state.lastSync != nil }
      if previousError != state.error { self.groupStatesError = state.error }
      if self.groupStatesRefreshing != state.refreshing { self.groupStatesRefreshing = state.refreshing }
      if state.lastSync != previousSync, state.lastSync != nil {
        self.groupStateLastLoadFailed = false
        self.setAlphaRESTFailure(nil)
        if groupsChanged { self.save() }
        if previousSync == nil || groupsChanged || previousError != nil {
          self.log.write("信息", "群未读状态已同步", "\(state.groups.count) 个群；\(state.groups.filter { $0.unread > 0 }.count) 个群有未读")
        }
      } else if !self.suppressingGroupStateFailure, wasRefreshing, !state.refreshing,
                self.groupStateLastLoadFailed, let failure = state.error {
        self.groupStateLastLoadFailed = false
        self.setAlphaRESTFailureMessage(failure, shortStatus: Self.classifyAlphaShortStatus(message: failure))
        if failure != previousError {
          self.log.write("警告", "群未读状态同步失败", failure)
        }
      }
    }
    return synchronizer
  }()

  @ObservationIgnored lazy var summaries: SummaryCoordinator = {
    let coordinator = SummaryCoordinator(state: snapshot.summaryState ?? SummaryState(),
      load: { [weak self] scope in
        guard let self, self.messageAdmission.allows(scope) else { throw CancellationError() }
        self.summaryStarted(scope)
        do {
          let snapshot = try await UnreadSnapshotLoader(source: AlphaClient(token: self.alphaToken, session: self.urlSession)).load(scope)
          guard self.messageAdmission.allows(scope) else { throw CancellationError() }
          self.setAlphaRESTFailure(nil)
          self.summaryLoaded(snapshot)
          return snapshot
        } catch {
          if !Self.isCancellation(error), self.messageAdmission.allows(scope) {
            self.setAlphaRESTFailure(error)
          }
          throw error
        }
      }, summarize: { [weak self] snapshot in
        guard let self else { throw CancellationError() }
        return try await self.summarizeSnapshot(snapshot)
      }, persist: { [weak self] state, completion in
        guard let self else { throw CancellationError() }
        try self.persistSummary(state, completion: completion)
      }, isAllowed: { [weak self] scope in
        self?.messageAdmission.allows(scope) ?? false
      }, trace: { [weak self] event, scope, fields in
        self?.log.record(DiagnosticRecord(category: .runtime, event: event, scope: scope?.key ?? "",
          output: DiagnosticRecord.safeText(try? JSONSerialization.data(withJSONObject: fields))))
        if let failure = fields["错误"] { self?.error = failure }
        if event == "摘要失败，保留任务退避重试", let scope, let self {
          self.updateSummaryRetryAtIfMatching(scopeKey: scope.key, retryAt: self.summaries.state.jobs[scope.key]?.retryAt)
        }
      })
    coordinator.changed = { [weak self] in self?.refreshQueueStatus() }
    return coordinator
  }()

  private final class WeakStoreBox {
    weak var store: AppStore?
  }

  init(disk: DiskStore = DiskStore(), configFile: AppConfigFile = AppConfigFile(),
       log: EventLog = .shared, urlSession: URLSession = .shared,
       remindersStore: RemindersStore? = nil,
       mailSource: MailSourceProtocol = AppleMailScriptSource(),
       pulseAlertStore: PulseAlertStore? = nil,
       userDefaults: UserDefaults = .standard) {
    let box = WeakStoreBox()
    self.disk = disk
    self.configFile = configFile
    self.log = log
    self.urlSession = urlSession
    self.remindersStore = remindersStore ?? RemindersStore(defaults: userDefaults)
    self.pulseAlertStore = pulseAlertStore ?? PulseAlertStore(
      persistence: PulseAlertPersistence(directory: disk.directory),
      onLog: { level, event, detail in
        box.store?.log.write(level, event, detail)
      }
    )
    self.mailStore = MailStore(
      persistence: MailPersistence(directory: disk.directory),
      source: mailSource,
      modelConfigProvider: {
        guard let store = box.store else {
          return ("", SummaryConfiguration.defaultBaseURL, CatalogModel.fallback(id: ""), "")
        }
        return store.resolvedMailModelConfiguration()
      },
      urlSession: urlSession,
      trace: { record in
        box.store?.log.record(record)
      },
      onFailure: { message in
        box.store?.recordPassiveMailAnalysisFailure(message)
      },
      userDefaults: userDefaults
    )
    box.store = self
    self.mailStore.onNewNotchMail = { [weak self] in
      guard let self else { return }
      self.log.write("信息", "新增待处理邮件", "已推入刘海关注流（当前待决策 \(self.mailStore.notchMails.count) 封）")
      self.markAttentionArrived()
      if !self.isQuiet {
        self.onAttention?()
      }
    }
    self.mailStore.onMailHealthChanged = { [weak self] _, _ in
      self?.syncMailHealthState()
    }
    self.pulseAlertStore.onNewNotchAlert = { [weak self] record in
      guard let self else { return }
      self.markAttentionArrived()
      if !self.isQuiet {
        if self.preferences.autoExpand {
          self.onAttention?()
        }
        self.notifyPulseAlert(record)
      }
    }
    self.remindersStore.wechatDeepLinkHandler = { [weak self] accountID, groupID, recordID in
      self?.openWeChatDeepLink(accountID: accountID, groupID: groupID, recordID: recordID)
    }
    self.remindersStore.pulseDeepLinkHandler = { [weak self] alertID in
      self?.openPulseDeepLink(alertID: alertID)
    }
    self.remindersStore.onRemindersCatalogOrItemsChanged = { [weak self] in
      guard let self else { return }
      self.mailStore.reconcileWithReminders(self.remindersStore)
      self.pulseAlertStore.reconcileWithReminders(self.remindersStore)
    }
    if self.remindersStore.hasLoadedRemindersAtLeastOnce {
      self.mailStore.reconcileWithReminders(self.remindersStore)
      self.pulseAlertStore.reconcileWithReminders(self.remindersStore)
    }
    do { snapshot = try disk.load() } catch {
      persistenceHealthy = false
      self.error = "本地状态无法读取，未覆盖旧文件。请先备份并检查：\(disk.directory.path)"
    }
    if persistenceHealthy {
      _ = snapshot.migrateWhitelist()
      snapshot.migrateSummaryWorkflow()
      snapshot.migrateAlphaREST()
      let covered = snapshot.migrateDigestCoverage()
      if covered > 0 { log.write("信息", "旧摘要覆盖关系已补算", "\(covered) 条旧摘要被同群较新摘要完整覆盖，不再待阅；历史保留") }
      snapshot.discardExcludedProcessing(admission: messageAdmission)
      save()
    }
    self.pulseAlertStore.applyConfiguration(snapshot.preferences.pulseAlertConfiguration)
    syncUpstreamConfigState()
    log.write("信息", "应用启动", "本地语义筛选：\(semantic.available ? "可用":"不可用，使用称呼及关键词筛选")")
  }

  func resolvedMailModelConfiguration() -> (key: String, baseURL: String, model: CatalogModel, reasoning: String) {
    let config = preferences.summaryConfiguration
    let modelID = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedModel: CatalogModel
    if !modelID.isEmpty {
      resolvedModel = models.first(where: { $0.id == modelID }) ?? CatalogModel.fallback(id: modelID)
    } else if let first = models.first {
      resolvedModel = first
    } else {
      resolvedModel = CatalogModel.fallback(id: "")
    }
    return (cpaKey, config.baseURL, resolvedModel, config.reasoning)
  }

  func recordPassiveMailAnalysisFailure(_ message: String) {
    let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }
    self.error = trimmed
    let shortStatus = Self.classifySummaryShortStatus(message: trimmed)
    recordUpstreamIssue(.summary, shortStatus: shortStatus, reason: trimmed)
    log.write("警告", "邮件 AI 摘要失败", trimmed)
  }

  func enqueue(_ group: String, trigger: SummaryTrigger = .immediate) {
    guard messageAdmission.allows(account: preferences.accountID, group: group) else { return }
    summaries.enqueue(ConversationScope(account: preferences.accountID, group: group), trigger: trigger)
  }

  func refreshQueueStatus() {
    let jobs = summaries.state.jobs.values
    let immediate = jobs.filter { !$0.running && $0.sources.contains(.immediate) }.count
    let periodic = jobs.filter { !$0.running && !$0.sources.contains(.immediate) }.count
    let active = !summaries.active.isEmpty
    let description = "即时等待 \(immediate) · 定时等待 \(periodic) · 正在摘要 \(summaries.active.count)/\(preferences.concurrentSummaries)"
    if analyzing != active { analyzing = active }
    if queueDescription != description { queueDescription = description }
    refreshActivity()
  }

  func summarizeSnapshot(_ unread: UnreadSnapshot) async throws -> AIResult {
    guard messageAdmission.allows(unread.scope) else { throw CancellationError() }
    let prefs = preferences
    let config = prefs.summaryConfiguration
    let modelID = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
    let requestGeneration = generation
    let requestKey = cpaKey
    let requestConfig = config
    do {
      guard !requestKey.isEmpty else { throw AppFailure.message("请在连接与模型中配置摘要模型 API Key") }
      guard !modelID.isEmpty else { throw AppFailure.message("请在连接与模型中填写摘要模型名称") }
      // 不再自动拉取 /models，直接使用已缓存目录项或保守默认模型对象。
      let model = models.first(where: { $0.id == modelID }) ?? CatalogModel.fallback(id: modelID)
      let client = CPAClient(key: requestKey, baseURL: config.baseURL, systemPrompt: prefs.cpaSystemPrompt,
                             session: urlSession, trace: { [weak self] record in
        guard let self, self.messageAdmission.allows(unread.scope) else { return }
        var scoped = record
        scoped.scope = unread.scope.key
        self.log.record(scoped)
      })
      let budget = client.inputBudget(for: model)
      guard budget > 0 else { throw AppFailure.message("摘要提示词超过所选模型的输入预算，请缩短提示词或更换模型") }
      let summarizer = SnapshotSummarizer(budget: budget, names: prefs.names, keywords: prefs.keywords,
                                        selfID: activeAccount?.subjectID ?? "")
      let result = try await summarizer.run(unread.messages) { input, ids in
        try Task.checkCancellation()
        guard self.messageAdmission.allows(unread.scope) else { throw CancellationError() }
        self.summaryRequest(unread.scope, stage: input.stage)
        return try await client.summarize(input, allowedIDs: ids, model: model, reasoning: config.reasoning)
      }
      if self.messageAdmission.allows(unread.scope),
         self.generation == requestGeneration,
         self.cpaKey == requestKey,
         self.preferences.summaryConfiguration == requestConfig {
        self.lastSummaryFailedScope = nil
        self.clearUpstreamIssue(.summary)
      }
      return result
    } catch {
      if !Self.isCancellation(error),
         self.messageAdmission.allows(unread.scope),
         self.generation == requestGeneration,
         self.cpaKey == requestKey,
         self.preferences.summaryConfiguration == requestConfig {
        let retryAt: Date?
        if let job = self.summaries.state.jobs[unread.scope.key] {
          retryAt = Self.exponentialRetryDate(attempts: job.attempts + 1)
        } else {
          retryAt = nil
        }
        self.lastSummaryFailedScope = unread.scope.key
        self.recordUpstreamIssue(.summary,
                                 shortStatus: Self.classifySummaryShortStatus(error),
                                 reason: error.localizedDescription,
                                 retryAt: retryAt)
      }
      throw error
    }
  }

  private func persistSummary(_ state: SummaryState, completion: SummaryCompletion?) throws {
    guard persistenceHealthy else { throw AppFailure.message("本地状态不可写，未推进摘要成功标记") }
    var candidate = snapshot
    candidate.summaryState = state
    var newAttentions: [Attention] = []
    if let completion {
      let unread = completion.snapshot, result = completion.result
      guard messageAdmission.allows(unread.scope) else { throw CancellationError() }
      candidate.digests.append(Digest(accountID: unread.scope.account, groupID: unread.scope.group, groupName: unread.groupName,
        text: result.summary, count: unread.messages.count, evidence: unread.messages, related: result.relevant,
        relevanceReason: result.relevanceReason,
        suggestedDueDateISO: result.dueDateISO, suggestedDueTimeHHMM: result.dueTimeHHMM))
      candidate.digests = Array(candidate.digests.suffix(500))
      // 与新摘要同一次原子落盘：落盘失败时覆盖标记也不生效。
      DigestCoverage.apply(&candidate.digests, scope: unread.scope)
      for judgment in result.judgements where judgment.needsResponse && judgment.confidence == "high" {
        if let message = unread.messages.first(where: { $0.id == judgment.messageID }),
           message.senderID.isEmpty || message.senderID != activeAccount?.subjectID,
           !candidate.attentions.contains(where: { $0.id == message.key }) {
          let item = Attention(
            message: message, groupName: unread.groupName, title: judgment.title,
            reason: "AI 判断：\(judgment.reason)", definite: false,
            suggestedDueDateISO: judgment.dueDateISO ?? result.dueDateISO,
            suggestedDueTimeHHMM: judgment.dueTimeHHMM ?? result.dueTimeHHMM
          )
          candidate.attentions.append(item); newAttentions.append(item)
        }
      }
    }
    // 不能使用吞掉错误的 save()。标记、摘要、待办必须作为同一快照原子保存成功。
    try disk.save(candidate)
    // 仅待办变化时界面无需刷新；有摘要结果时才发布新快照。summaryState 的权威来源是协调器。
    if completion != nil { snapshot = candidate }
    if let completion {
      lastAnalysis = Date()
      if !isQuiet {
        for item in newAttentions { notify(item) }
        if !newAttentions.isEmpty || completion.result.relevant { markAttentionArrived() }
        if preferences.autoExpand, completion.result.relevant { onAttention?() }
      }
    }
  }

  func addAttention(_ item: Attention) {
    guard messageAdmission.allows(item.message), !snapshot.attentions.contains(where: { $0.id == item.id }) else { return }
    snapshot.attentions.append(item)
    log.write(
      "信息", "新增相关提醒",
      "群 \(EventLog.ref(item.message.groupID))；消息 \(EventLog.ref(item.id))；\(item.definite ? "直接命中":"AI判断")"
    )
    markAttentionArrived()
    if !isQuiet {
      if preferences.autoExpand { onAttention?() }
      notify(item)
    }
  }

  func readRelatedSummary(_ digest: Digest) {
    readFocusEntries([.summary(digest)])
  }

  func readSummaries(_ digests: [Digest]) {
    setViewed(digestIDs: Set(digests.filter { $0.accountID == preferences.accountID }.map(\.id)))
  }

  func setViewed(digestIDs: Set<UUID> = [], attentionIDs: Set<String> = []) {
    guard persistenceHealthy else { error = "本地状态不可写，未更新摘要已阅状态"; return }
    guard !digestIDs.isEmpty || !attentionIDs.isEmpty else { return }
    var candidate = snapshot
    candidate.summaryState = summaries.state
    candidate.markViewed(account: preferences.accountID, digestIDs: digestIDs, attentionIDs: attentionIDs)
    do {
      try disk.save(candidate)
      snapshot = candidate
      log.write("信息", "内容已阅", "摘要 \(digestIDs.count) 批，提醒 \(attentionIDs.count) 条；仅更新群岛状态")
    } catch {
      self.error = "摘要已阅状态保存失败：\(error.localizedDescription)"
      log.write("错误", "已阅状态保存失败")
    }
  }

  func resolve(_ item: Attention) {
    guard let index = snapshot.attentions.firstIndex(where: { $0.id == item.id }) else { return }
    snapshot.attentions[index].status = "done"
    save()
    log.write("信息", "提醒已处理", EventLog.ref(item.id))
  }

  func snooze(_ item: Attention) {
    guard let index = snapshot.attentions.firstIndex(where: { $0.id == item.id }) else { return }
    let wakeAt = Date().addingTimeInterval(900)
    snapshot.attentions[index].status = "snoozed"
    snapshot.attentions[index].remindAt = wakeAt
    if let currentNext = nextSnoozeWakeAt {
      nextSnoozeWakeAt = min(currentNext, wakeAt)
    } else {
      nextSnoozeWakeAt = wakeAt
    }
    save()
    log.write("信息", "稍后提醒", EventLog.ref(item.id))
  }

  func wakeSnoozed(now: Date = Date()) {
    if !snoozeScheduleDirty {
      guard let nextWake = nextSnoozeWakeAt, nextWake <= now else { return }
    }

    var changed = false
    var earliestRemaining: Date?
    for index in snapshot.attentions.indices
    where snapshot.attentions[index].status == "snoozed"
      && messageAdmission.allows(snapshot.attentions[index].message)
    {
      let remindAt = snapshot.attentions[index].remindAt ?? .distantFuture
      if remindAt <= now {
        snapshot.attentions[index].status = "pending"
        changed = true
        if !isQuiet {
          notify(snapshot.attentions[index])
          onAttention?()
        }
      } else if earliestRemaining == nil || remindAt < earliestRemaining! {
        earliestRemaining = remindAt
      }
    }
    nextSnoozeWakeAt = earliestRemaining
    snoozeScheduleDirty = false
    if changed { save() }
  }

  func requestNotifications() async {
    do {
      let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [
        .alert, .sound, .badge,
      ])
      update { $0.notifications = allowed }
      if !allowed { error = "系统通知未授权，可在系统设置中开启" }
    } catch { self.error = error.localizedDescription }
  }

  func notify(_ item: Attention) {
    guard preferences.notifications, !isQuiet else { return }
    let content = UNMutableNotificationContent()
    content.title = "\(item.groupName) · \(item.message.sender)"
    content.body = preferences.hideNotificationText ? "有人找你，点击查看" : item.title
    content.userInfo = ["attentionID": item.id]
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: item.id, content: content, trigger: nil)
    ) { _ in }
  }

  func notifyPulseAlert(_ record: PulseAlertRecord) {
    guard preferences.notifications, !isQuiet else { return }
    let content = UNMutableNotificationContent()
    content.title = "系统机能异常 · 群岛"
    content.body = record.title
    content.userInfo = ["pulseAlertID": record.id]
    UNUserNotificationCenter.current().add(
      UNNotificationRequest(identifier: "pulse.\(record.id)", content: content, trigger: nil)
    ) { _ in }
  }

  func toggleQuiet() {
    let quiet = isQuiet
    update { $0.dndUntil = quiet ? nil : Date().addingTimeInterval(3600) }
  }
}

enum Page: String, CaseIterable, Identifiable {
  case attention = "需要关注"
  case mail = "邮件待办"
  case reminders = "待办事项"
  case summary = "群聊摘要"
  case groups = "监听群聊"
  case rules = "关键词与规则"
  case appearance = "刘海与通知"
  case connection = "连接与模型"
  case logs = "运行日志"
  var id: String { rawValue }
  var icon: String {
    switch self {
    case .attention: return "circle.inset.filled"
    case .mail: return "envelope.badge"
    case .reminders: return "checklist"
    case .summary: return "text.alignleft"
    case .groups: return "square.grid.2x2"
    case .rules: return "command"
    case .appearance: return "macbook"
    case .connection: return "arrow.left.arrow.right"
    case .logs: return "doc.text.magnifyingglass"
    }
  }
}
