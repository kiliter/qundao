import Foundation

public struct Account: Identifiable, Codable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var subjectID: String
  public init(id: String, name: String, subjectID: String) {
    self.id = id
    self.name = name
    self.subjectID = subjectID
  }
}

public struct ChatGroup: Identifiable, Codable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var unread: Int
  public var lastActivityTimestamp: Int64?
  public init(id: String, name: String, unread: Int, lastActivityTimestamp: Int64? = nil) {
    self.id = id
    self.name = name
    self.unread = unread
    self.lastActivityTimestamp = lastActivityTimestamp
  }
}

public struct Message: Identifiable, Codable, Hashable, Sendable {
  public var id: String
  public var accountID: String
  public var groupID: String
  public var senderID: String
  public var sender: String
  public var text: String
  public var timestamp: Int64
  public var mentions: [String]
  public init(
    id: String, accountID: String, groupID: String, senderID: String, sender: String, text: String,
    timestamp: Int64, mentions: [String] = []
  ) {
    self.id = id
    self.accountID = accountID
    self.groupID = groupID
    self.senderID = senderID
    self.sender = sender
    self.text = text
    self.timestamp = timestamp
    self.mentions = mentions
  }
  public var key: String { "\(accountID)|\(groupID)|\(id)" }
  public var date: Date { Date(timeIntervalSince1970: Double(timestamp) / 1000) }
}

public struct Attention: Identifiable, Codable, Equatable, Sendable {
  public var id: String
  public var message: Message
  public var groupName: String
  public var title: String
  public var reason: String
  public var definite: Bool
  public var status: String
  public var remindAt: Date?
  /// AI 或规则推断的可选截止日期（yyyy-MM-dd），可选字段兼容旧数据。
  public var suggestedDueDateISO: String?
  /// AI 或规则推断的可选截止时刻（HH:mm），可选字段兼容旧数据。
  public var suggestedDueTimeHHMM: String?
  public init(
    message: Message, groupName: String, title: String, reason: String, definite: Bool,
    suggestedDueDateISO: String? = nil, suggestedDueTimeHHMM: String? = nil
  ) {
    self.id = message.key
    self.message = message
    self.groupName = groupName
    self.title = title
    self.reason = reason
    self.definite = definite
    self.status = "pending"
    self.suggestedDueDateISO = suggestedDueDateISO
    self.suggestedDueTimeHHMM = suggestedDueTimeHHMM
  }
}

public struct Digest: Identifiable, Codable, Equatable, Sendable {
  public var id: UUID = UUID()
  public var accountID: String
  public var groupID: String
  public var groupName: String
  public var date: Date = Date()
  public var related: Bool
  public var relevanceReason: String
  public var text: String
  public var count: Int
  public var evidence: [Message]
  /// 仅表示在群岛中已阅相关摘要，与 Alpha / 微信的消息已读状态相互独立。
  /// 可选字段让旧版本保存的相关摘要直接进入待关注列表。
  public var attentionReadAt: Date?
  /// 被同群较新且证据完整包含本摘要的相关摘要覆盖（其 ID）；可选字段兼容旧数据。
  /// 覆盖后不再待阅，也不计入小点，历史中保留。
  public var supersededBy: UUID?
  /// AI 推断的可选截止日期（yyyy-MM-dd），可选字段兼容旧数据。
  public var suggestedDueDateISO: String?
  /// AI 推断的可选截止时刻（HH:mm），可选字段兼容旧数据。
  public var suggestedDueTimeHHMM: String?
  public init(
    accountID: String, groupID: String, groupName: String, text: String, count: Int,
    evidence: [Message], related: Bool, relevanceReason: String,
    suggestedDueDateISO: String? = nil, suggestedDueTimeHHMM: String? = nil
  ) {
    self.related = related
    self.relevanceReason = relevanceReason
    self.accountID = accountID
    self.groupID = groupID
    self.groupName = groupName
    self.text = text
    self.count = count
    self.evidence = evidence
    self.suggestedDueDateISO = suggestedDueDateISO
    self.suggestedDueTimeHHMM = suggestedDueTimeHHMM
  }
}

public enum DockVisibilityMode: String, Codable, Equatable, CaseIterable, Sendable, Identifiable {
  case followWindow = "followWindow"
  case alwaysVisible = "alwaysVisible"
  case alwaysHidden = "alwaysHidden"

  public var id: String { rawValue }

  public var displayTitle: String {
    switch self {
    case .followWindow: return "跟随主窗口（推荐）"
    case .alwaysVisible: return "始终显示在 Dock"
    case .alwaysHidden: return "始终隐藏 Dock 图标"
    }
  }

  public var detailDescription: String {
    switch self {
    case .followWindow:
      return "打开主窗口时在 Dock 显示，关闭主窗口时隐藏 Dock 图标并在后台继续运行（刘海与菜单栏常驻，不退出进程）。"
    case .alwaysVisible:
      return "始终在 Dock 栏保留群岛图标；关闭主窗口后不会退出进程，仍可在后台持续监听。"
    case .alwaysHidden:
      return "始终隐藏 Dock 图标；关闭主窗口后在后台继续运行，可通过菜单栏图标或顶部刘海重新打开主窗口。"
    }
  }
}

public struct Preferences: Codable, Equatable, Sendable {
  public var accountID = ""
  public var selectedGroups: Set<String> = []
  public var groupsInitialized = false
  public var semanticEnabled = true
  public var names: [String] = []
  public var keywords: [String] = []
  public var cpaBaseURL: String?
  public var model = ""
  public var reasoning = ""
  public var summaryConfiguration: SummaryConfiguration {
    let trimmedBaseURL = cpaBaseURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return SummaryConfiguration(
      baseURL: trimmedBaseURL.isEmpty ? SummaryConfiguration.defaultBaseURL : trimmedBaseURL,
      model: model,
      reasoning: reasoning
    )
  }
  // 可选字段兼容旧版状态；缺省或空白时使用内置提示词。
  public var cpaSystemPrompt: String?
  public var jevSystemPrompt: String?
  public var intervalMinutes = 15
  public var aiEnabled = true
  public var immediateMentions = true
  public var notifications = false
  public var hideNotificationText = true
  public var hover = true
  public var autoExpand = true
  public var dndUntil: Date?
  public var autoStart = false
  // 旧状态没有此字段时继续保留可解码性；新增 dockVisibilityMode 默认跟随主窗口。
  public var hideDockIcon: Bool?
  public var hidesDockIcon: Bool { hideDockIcon ?? false }
  public var dockVisibilityMode: DockVisibilityMode?
  public var effectiveDockVisibilityMode: DockVisibilityMode {
    if let dockVisibilityMode {
      return dockVisibilityMode
    }
    if hideDockIcon == true {
      return .alwaysHidden
    }
    return .followWindow
  }
  // 可选字段保证旧版状态可以直接读取；宽度为空时使用适配屏幕的默认值。
  public var whitelistVersion: Int? = 2
  public var previousSelectedGroups: Set<String>?
  public var notchCompactWidth: Double?
  public var notchExpandedWidth: Double?
  // nil 为自动选择；屏幕断开时保留 UUID 与名称，接回后恢复。旧状态保持自动选择。
  public var notchDisplayID: String?
  public var notchDisplayName: String?
  // nil 表示不监控网速；只采样所选网卡，避免读取其他网卡出错。旧状态缺省为 nil。
  public var pulseNetworkInterface: String?
  // 后台定时机能巡检与异常关注阈值配置（可选字段保证旧版状态无缝解码）。
  public var pulseMonitorEnabled: Bool?
  public var pulseMonitorIntervalSeconds: Int?
  public var pulseCPUAlertEnabled: Bool?
  public var pulseCPUThresholdPercent: Double?
  public var pulseMemoryAlertEnabled: Bool?
  public var pulseMemoryThresholdPercent: Double?
  public var pulseUploadAlertEnabled: Bool?
  public var pulseUploadThresholdMBps: Double?

  public var isPulseMonitorEnabled: Bool { pulseMonitorEnabled ?? true }
  public var effectivePulseMonitorIntervalSeconds: Int {
    PulseAlertConfiguration.clampIntervalSeconds(pulseMonitorIntervalSeconds ?? PulseAlertConfiguration.defaultIntervalSeconds)
  }
  public var isPulseCPUAlertEnabled: Bool { pulseCPUAlertEnabled ?? true }
  public var effectivePulseCPUThresholdPercent: Double {
    PulseAlertConfiguration.clampCPUThresholdPercent(pulseCPUThresholdPercent ?? PulseAlertConfiguration.defaultCPUThresholdPercent)
  }
  public var isPulseMemoryAlertEnabled: Bool { pulseMemoryAlertEnabled ?? true }
  public var effectivePulseMemoryThresholdPercent: Double {
    PulseAlertConfiguration.clampMemoryThresholdPercent(pulseMemoryThresholdPercent ?? PulseAlertConfiguration.defaultMemoryThresholdPercent)
  }
  public var isPulseUploadAlertEnabled: Bool { pulseUploadAlertEnabled ?? true }
  public var effectivePulseUploadThresholdMBps: Double {
    PulseAlertConfiguration.clampUploadThresholdMBps(pulseUploadThresholdMBps ?? PulseAlertConfiguration.defaultUploadThresholdMBps)
  }
  public var effectivePulseUploadThresholdBps: Double {
    effectivePulseUploadThresholdMBps * 1_048_576.0
  }
  public var pulseAlertConfiguration: PulseAlertConfiguration {
    PulseAlertConfiguration(
      enabled: isPulseMonitorEnabled,
      intervalSeconds: effectivePulseMonitorIntervalSeconds,
      networkInterface: pulseNetworkInterface,
      cpuEnabled: isPulseCPUAlertEnabled,
      cpuThresholdPercent: effectivePulseCPUThresholdPercent,
      memoryEnabled: isPulseMemoryAlertEnabled,
      memoryThresholdPercent: effectivePulseMemoryThresholdPercent,
      uploadEnabled: isPulseUploadAlertEnabled,
      uploadThresholdMBps: effectivePulseUploadThresholdMBps
    )
  }
  public var summaryConcurrency: Int?
  public var realtimeCapacity: Int?
  public var realtimeFlushSeconds: Double?
  public var concurrentSummaries: Int { min(8, max(1, summaryConcurrency ?? 3)) }
  public var bufferCapacity: Int { min(500, max(1, realtimeCapacity ?? 30)) }
  public var bufferInterval: Double { min(30, max(0.5, realtimeFlushSeconds ?? 3)) }
  public var decisionMethod: String?
  public var jevModel: String?
  public var jevBaseURL: String?
  public var jevAPI: JevAPI?
  public var jevThreshold: Double?
  public var jevConfiguration: JevConfiguration {
    let preset: JevConfiguration = jevBaseURL == nil && jevModel != nil ? .typeSafe : .openRouter
    return JevConfiguration(
      baseURL: jevBaseURL ?? preset.baseURL,
      api: jevAPI ?? preset.api,
      model: jevModel ?? preset.model
    )
  }
  public var usesJev: Bool { decisionMethod == "jev" }
  public var decisionThreshold: Double { min(0.95, max(0.5, jevThreshold ?? 0.75)) }
  public init() {}
}

public struct Checkpoint: Codable, Equatable, Sendable {
  public var after: Int64
  public var cursor: String?
  public var upper: Int64?
  public var baseline: Bool = false
  public var remaining: Int?
  public init(
    after: Int64, cursor: String? = nil, upper: Int64? = nil, baseline: Bool = false,
    remaining: Int? = nil
  ) {
    self.after = after
    self.cursor = cursor
    self.upper = upper
    self.baseline = baseline
    self.remaining = remaining
  }
}

public struct AppSnapshot: Codable, Sendable {
  public var preferences = Preferences()
  public var groups: [ChatGroup] = []
  public var messages: [Message] = []
  public var attentions: [Attention] = []
  public var digests: [Digest] = []
  public var checkpoints: [String: Checkpoint] = [:]
  /// 旧版同步兼容字段；摘要去重唯一依据为 `SummaryState.markers`。
  public var analyzed: Set<String> = []
  public var seen: Set<String> = []
  public var pendingAI: Set<String> = []
  public var pendingJev: Set<String>?
  public var pendingPeriodic: Set<String>?
  public var summaryState: SummaryState?
  public var realtimeBuffer: RealtimeBuffer?
  public var decisionBatches: [DecisionBatch]?
  public var alphaRESTVersion: Int?
  public init() {}
  /// 补算同群摘要覆盖关系；幂等，返回本次新标记数。只打标记，不删除摘要或日志。
  @discardableResult public mutating func migrateDigestCoverage() -> Int { DigestCoverage.apply(&digests) }
  public mutating func migrateSummaryWorkflow() {
    guard summaryState == nil else { return }
    var state = SummaryState()
    var decisions: [ConversationScope: [Message]] = [:]
    for message in messages {
      let scope = ConversationScope(account: message.accountID, group: message.groupID)
      for trigger in [SummaryTrigger.immediate, .periodic] {
        let pending = trigger == .immediate ? pendingAI : (pendingPeriodic ?? [])
        if pending.contains(message.key) {
          if state.jobs[scope.key] == nil {
            state.jobs[scope.key] = SummaryJob(scope: scope, trigger: trigger)
          } else {
            state.jobs[scope.key]?.sources.insert(trigger)
          }
        }
      }
      if pendingJev?.contains(message.key) == true { decisions[scope, default: []].append(message) }
    }
    summaryState = state
    decisionBatches = decisions.map { DecisionBatch(scope: $0.key, messages: $0.value) }
    realtimeBuffer = RealtimeBuffer()
    pendingAI = []
    pendingPeriodic = []
    pendingJev = []
  }
  /// 旧版自动选择的范围无法与手动选择区分，保留备份后迁移到显式白名单。
  @discardableResult public mutating func migrateWhitelist() -> Bool {
    guard (preferences.whitelistVersion ?? 0) < 2 else { return false }
    preferences.previousSelectedGroups = preferences.selectedGroups
    preferences.selectedGroups = []
    preferences.whitelistVersion = 2
    return true
  }
}

public enum AppFailure: LocalizedError, Sendable {
  case message(String)
  public var errorDescription: String? {
    if case .message(let text) = self { return text }
    return nil
  }
}

extension Dictionary where Key == String, Value == Any {
  /// 读取字符串或非布尔数值的字符串形式（排除 JSON `true`/`false` 避免混淆为 `"1"`/`"0"`）。
  public func string(_ key: String) -> String {
    JSONObjectReader.nonBoolString(self[key])
  }
  /// 读取整数值（排除 JSON `true`/`false`）；需要区分缺失与 0 时请使用 `JSONObjectReader.strictInt`。
  public func int(_ key: String) -> Int {
    JSONObjectReader.strictInt(self[key]) ?? 0
  }
}
