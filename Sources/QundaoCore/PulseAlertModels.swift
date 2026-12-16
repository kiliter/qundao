import Foundation

// MARK: - 后台机能巡检配置与异常维度

/// 后台定时机能巡检支持的异常监控维度。
public enum PulseAnomalyKind: String, Codable, Equatable, Hashable, CaseIterable, Identifiable, Sendable {
  case cpu = "cpu"
  case memory = "memory"
  case upload = "upload"

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .cpu: return "CPU"
    case .memory: return "内存"
    case .upload: return "上传流量"
    }
  }

  public var symbolName: String {
    switch self {
    case .cpu: return "cpu"
    case .memory: return "memorychip"
    case .upload: return "arrow.up.circle.fill"
    }
  }

  public var sortOrder: Int {
    switch self {
    case .cpu: return 0
    case .memory: return 1
    case .upload: return 2
    }
  }
}

/// 后台定时机能巡检的阈值与周期配置快照。
public struct PulseAlertConfiguration: Codable, Equatable, Sendable {
  public static let defaultIntervalSeconds: Int = 60
  public static let minIntervalSeconds: Int = 10
  public static let maxIntervalSeconds: Int = 3600

  public static let defaultCPUThresholdPercent: Double = 80.0
  public static let minCPUThresholdPercent: Double = 10.0
  public static let maxCPUThresholdPercent: Double = 100.0

  public static let defaultMemoryThresholdPercent: Double = 90.0
  public static let minMemoryThresholdPercent: Double = 30.0
  public static let maxMemoryThresholdPercent: Double = 99.0

  public static let defaultUploadThresholdMBps: Double = 5.0
  public static let minUploadThresholdMBps: Double = 0.05
  public static let maxUploadThresholdMBps: Double = 1000.0

  public var enabled: Bool
  public var intervalSeconds: Int
  public var networkInterface: String?
  public var cpuEnabled: Bool
  public var cpuThresholdPercent: Double
  public var memoryEnabled: Bool
  public var memoryThresholdPercent: Double
  public var uploadEnabled: Bool
  public var uploadThresholdMBps: Double

  public var uploadThresholdBps: Double {
    uploadThresholdMBps * 1_048_576.0
  }

  public var normalizedNetworkInterface: String? {
    guard let trimmed = networkInterface?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty
    else {
      return nil
    }
    return trimmed
  }

  public var hasAnyEnabledRule: Bool {
    cpuEnabled || memoryEnabled || (uploadEnabled && normalizedNetworkInterface != nil)
  }

  public init(
    enabled: Bool = true,
    intervalSeconds: Int = Self.defaultIntervalSeconds,
    networkInterface: String? = nil,
    cpuEnabled: Bool = true,
    cpuThresholdPercent: Double = Self.defaultCPUThresholdPercent,
    memoryEnabled: Bool = true,
    memoryThresholdPercent: Double = Self.defaultMemoryThresholdPercent,
    uploadEnabled: Bool = true,
    uploadThresholdMBps: Double = Self.defaultUploadThresholdMBps
  ) {
    self.enabled = enabled
    self.intervalSeconds = Self.clampIntervalSeconds(intervalSeconds)
    if let trimmed = networkInterface?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
      self.networkInterface = trimmed
    } else {
      self.networkInterface = nil
    }
    self.cpuEnabled = cpuEnabled
    self.cpuThresholdPercent = Self.clampCPUThresholdPercent(cpuThresholdPercent)
    self.memoryEnabled = memoryEnabled
    self.memoryThresholdPercent = Self.clampMemoryThresholdPercent(memoryThresholdPercent)
    self.uploadEnabled = uploadEnabled
    self.uploadThresholdMBps = Self.clampUploadThresholdMBps(uploadThresholdMBps)
  }

  public static func clampIntervalSeconds(_ raw: Int) -> Int {
    min(maxIntervalSeconds, max(minIntervalSeconds, raw))
  }

  public static func clampCPUThresholdPercent(_ raw: Double) -> Double {
    guard raw.isFinite else { return defaultCPUThresholdPercent }
    return min(maxCPUThresholdPercent, max(minCPUThresholdPercent, raw))
  }

  public static func clampMemoryThresholdPercent(_ raw: Double) -> Double {
    guard raw.isFinite else { return defaultMemoryThresholdPercent }
    return min(maxMemoryThresholdPercent, max(minMemoryThresholdPercent, raw))
  }

  public static func clampUploadThresholdMBps(_ raw: Double) -> Double {
    guard raw.isFinite else { return defaultUploadThresholdMBps }
    return min(maxUploadThresholdMBps, max(minUploadThresholdMBps, raw))
  }
}

// MARK: - 机能异常证据、Top 占用与三态生命周期模型

/// 机能异常在应用内的唯一三态生命周期（与邮件待办完全对齐）：暂不处理 / 已添加待办事项 / 已忽略。
public enum PulseAlertLifecycleState: String, Codable, Equatable, CaseIterable, Sendable {
  case deferred = "deferred"
  case added = "added"
  case ignored = "ignored"

  public var displayName: String {
    switch self {
    case .deferred: return "暂不处理"
    case .added: return "已添加待办事项"
    case .ignored: return "已忽略"
    }
  }
}

/// 单项超阈值指标的结构化快照。
public struct PulseAnomalyTrigger: Identifiable, Codable, Equatable, Sendable {
  public var id: String { kind.rawValue }
  public var kind: PulseAnomalyKind
  public var measuredValue: Double
  public var thresholdValue: Double
  public var formattedMeasured: String
  public var formattedThreshold: String
  public var detailText: String

  public init(
    kind: PulseAnomalyKind,
    measuredValue: Double,
    thresholdValue: Double,
    formattedMeasured: String,
    formattedThreshold: String,
    detailText: String
  ) {
    self.kind = kind
    self.measuredValue = measuredValue
    self.thresholdValue = thresholdValue
    self.formattedMeasured = formattedMeasured
    self.formattedThreshold = formattedThreshold
    self.detailText = detailText
  }

  /// 用于胶囊展示的紧凑对比文本（如 `"CPU 92% ≥ 80%"`）。
  public var badgeText: String {
    switch kind {
    case .cpu:
      return "CPU \(formattedMeasured) ≥ \(formattedThreshold)"
    case .memory:
      return "内存 \(formattedMeasured) ≥ \(formattedThreshold)"
    case .upload:
      return "上传 \(formattedMeasured) ≥ \(formattedThreshold)"
    }
  }
}

/// 异常发生时的 Top 高占用应用 / 进程快照项（含应用图标路径与量化指标，向后兼容旧版 SQLite 记录）。
public struct PulseTopOffender: Identifiable, Codable, Equatable, Sendable {
  public var id: String
  public var displayName: String
  public var metricText: String
  public var processCount: Int
  public var bundlePath: String?
  /// `"app"` / `"xpc"` / `"java"` / `"process"` / `"system"`
  public var kindRaw: String
  public var cpuPercent: Double?
  public var memoryBytes: UInt64?

  public init(
    id: String,
    displayName: String,
    metricText: String,
    processCount: Int = 1,
    bundlePath: String? = nil,
    kindRaw: String = "process",
    cpuPercent: Double? = nil,
    memoryBytes: UInt64? = nil
  ) {
    self.id = id
    self.displayName = displayName
    self.metricText = metricText
    self.processCount = processCount
    self.bundlePath = bundlePath
    self.kindRaw = kindRaw
    self.cpuPercent = cpuPercent
    self.memoryBytes = memoryBytes
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case displayName
    case metricText
    case processCount
    case bundlePath
    case kindRaw
    case cpuPercent
    case memoryBytes
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.id = try c.decode(String.self, forKey: .id)
    self.displayName = try c.decode(String.self, forKey: .displayName)
    self.metricText = try c.decode(String.self, forKey: .metricText)
    self.processCount = try c.decodeIfPresent(Int.self, forKey: .processCount) ?? 1
    self.bundlePath = try c.decodeIfPresent(String.self, forKey: .bundlePath)
    if let explicitKind = try c.decodeIfPresent(String.self, forKey: .kindRaw) {
      self.kindRaw = explicitKind
    } else if self.bundlePath != nil || self.id.hasPrefix("app:") {
      self.kindRaw = "app"
    } else if self.id.hasPrefix("java:") {
      self.kindRaw = "java"
    } else if self.id.hasPrefix("xpc:") {
      self.kindRaw = "xpc"
    } else {
      self.kindRaw = "process"
    }
    self.cpuPercent = try c.decodeIfPresent(Double.self, forKey: .cpuPercent)
    self.memoryBytes = try c.decodeIfPresent(UInt64.self, forKey: .memoryBytes)
  }

  public var compactDescription: String {
    if processCount > 1 {
      return "\(displayName)×\(processCount) (\(metricText))"
    }
    return "\(displayName) (\(metricText))"
  }
}

/// 单条后台机能异常关注记录。
public struct PulseAlertRecord: Identifiable, Codable, Equatable, Sendable {
  public var id: String
  public var detectedAt: Date
  public var updatedAt: Date
  public var occurrenceCount: Int
  public var triggers: [PulseAnomalyTrigger]
  public var topOffenders: [PulseTopOffender]
  public var title: String
  public var summary: String
  public var suggestedTodoTitle: String
  public var lifecycleState: PulseAlertLifecycleState {
    didSet {
      if lifecycleState != .deferred {
        dismissedFromNotch = true
      }
    }
  }
  /// 新触发告警初始为 `false`（同时出现在顶部刘海与主窗口「需要关注」中）；
  /// 用户在刘海点击「暂不处理 / 添加待办 / 忽略」后设为 `true`。
  public var dismissedFromNotch: Bool
  public var addedReminderID: String?
  public var targetCalendarID: String?

  public var isVisibleInNotch: Bool {
    lifecycleState == .deferred && !dismissedFromNotch
  }

  public var kinds: Set<PulseAnomalyKind> {
    Set(triggers.map(\.kind))
  }

  public var deepLinkURLString: String {
    PulseDeepLinkBuilder.buildURLString(alertID: id)
  }

  public init(
    id: String = UUID().uuidString,
    detectedAt: Date = Date(),
    updatedAt: Date? = nil,
    occurrenceCount: Int = 1,
    triggers: [PulseAnomalyTrigger],
    topOffenders: [PulseTopOffender] = [],
    title: String,
    summary: String,
    suggestedTodoTitle: String,
    lifecycleState: PulseAlertLifecycleState = .deferred,
    dismissedFromNotch: Bool = false,
    addedReminderID: String? = nil,
    targetCalendarID: String? = nil
  ) {
    self.id = id
    self.detectedAt = detectedAt
    self.updatedAt = updatedAt ?? detectedAt
    self.occurrenceCount = max(1, occurrenceCount)
    self.triggers = triggers.sorted { $0.kind.sortOrder < $1.kind.sortOrder }
    self.topOffenders = topOffenders
    self.title = title
    self.summary = summary
    self.suggestedTodoTitle = suggestedTodoTitle
    let hasReminder = !(addedReminderID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    if hasReminder {
      self.lifecycleState = .added
      self.dismissedFromNotch = true
    } else {
      self.lifecycleState = lifecycleState == .added ? .deferred : lifecycleState
      self.dismissedFromNotch = self.lifecycleState == .deferred ? dismissedFromNotch : true
    }
    self.addedReminderID = hasReminder ? addedReminderID?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    self.targetCalendarID = targetCalendarID
  }
}

// MARK: - 机能异常纯函数评估器

public struct PulseAlertEvaluation: Sendable, Equatable {
  public var triggers: [PulseAnomalyTrigger]
  public var topOffenders: [PulseTopOffender]
  public var title: String
  public var summary: String
  public var suggestedTodoTitle: String

  public var kinds: Set<PulseAnomalyKind> {
    Set(triggers.map(\.kind))
  }

  public func makeRecord(id: String = UUID().uuidString, now: Date = Date()) -> PulseAlertRecord {
    PulseAlertRecord(
      id: id,
      detectedAt: now,
      updatedAt: now,
      occurrenceCount: 1,
      triggers: triggers,
      topOffenders: topOffenders,
      title: title,
      summary: summary,
      suggestedTodoTitle: suggestedTodoTitle,
      lifecycleState: .deferred,
      dismissedFromNotch: false
    )
  }
}

public enum PulseAlertEvaluator {
  private static let posixLocale = Locale(identifier: "en_US_POSIX")

  /// 先快速检查整机实时指标命中的异常维度（用于决定是否需要按需补采进程 Top 榜，平时零进程遍历开销）。
  public static func matchedTriggers(
    metrics: PulseLiveMetrics,
    config: PulseAlertConfiguration,
    deltaTxBytes: UInt64? = nil,
    windowSeconds: Double? = nil
  ) -> [PulseAnomalyTrigger] {
    var triggers: [PulseAnomalyTrigger] = []

    // 1. CPU 使用率阈值判断
    if config.cpuEnabled,
       let cpu = metrics.cpu,
       cpu.totalPercent.isFinite,
       cpu.totalPercent >= config.cpuThresholdPercent
    {
      let measuredStr = PulseFormat.percent(cpu.totalPercent)
      let thresholdStr = formatPercentThreshold(config.cpuThresholdPercent)
      let loadStr = String(format: "%.1f", locale: posixLocale, metrics.load1)
      let detail = "用户 \(PulseFormat.percent(cpu.userPercent)) · 系统 \(PulseFormat.percent(cpu.systemPercent)) · 负载 \(loadStr)（\(metrics.coreCount)核）"
      triggers.append(
        PulseAnomalyTrigger(
          kind: .cpu,
          measuredValue: cpu.totalPercent,
          thresholdValue: config.cpuThresholdPercent,
          formattedMeasured: measuredStr,
          formattedThreshold: thresholdStr,
          detailText: detail
        )
      )
    }

    // 2. 内存占用率阈值判断
    if config.memoryEnabled,
       metrics.memory.totalBytes > 0
    {
      let memPercent = metrics.memoryUsedFraction * 100.0
      if memPercent.isFinite, memPercent >= config.memoryThresholdPercent {
        let measuredStr = PulseFormat.percent(memPercent)
        let thresholdStr = formatPercentThreshold(config.memoryThresholdPercent)
        let pressureLabel: String = switch metrics.memory.pressure {
        case .normal: "正常"
        case .warning: "紧张"
        case .critical: "严重"
        }
        let usedBytesStr = PulseFormat.bytes(metrics.memory.usedBytes)
        let totalBytesStr = PulseFormat.bytes(metrics.memory.totalBytes)
        let swapBytesStr = PulseFormat.bytes(metrics.memory.swapUsedBytes)
        let detail = "已用 \(usedBytesStr)/\(totalBytesStr) · 压力\(pressureLabel) · 交换 \(swapBytesStr)"
        triggers.append(
          PulseAnomalyTrigger(
            kind: .memory,
            measuredValue: memPercent,
            thresholdValue: config.memoryThresholdPercent,
            formattedMeasured: measuredStr,
            formattedThreshold: thresholdStr,
            detailText: detail
          )
        )
      }
    }

    // 3. 上传流量（上行速率）阈值判断（严格仅针对已选择的监控网卡）
    if config.uploadEnabled,
       let iface = config.normalizedNetworkInterface,
       let txBps = metrics.netTxBps,
       txBps.isFinite,
       txBps >= config.uploadThresholdBps
    {
      let rateStr = "\(PulseFormat.rate(txBps))/s"
      let thresholdStr = "\(PulseFormat.rate(config.uploadThresholdBps))/s"
      var detailParts = ["网卡 \(iface)"]
      if let deltaTxBytes, deltaTxBytes > 0 {
        if let windowSeconds, windowSeconds >= 2 {
          detailParts.append("近 \(Int(windowSeconds.rounded())) 秒上传 \(PulseFormat.bytes(deltaTxBytes))")
        } else {
          detailParts.append("采样上传 \(PulseFormat.bytes(deltaTxBytes))")
        }
      }
      if let rxBps = metrics.netRxBps, rxBps.isFinite {
        detailParts.append("下行 \(PulseFormat.rate(rxBps))/s")
      }
      triggers.append(
        PulseAnomalyTrigger(
          kind: .upload,
          measuredValue: txBps,
          thresholdValue: config.uploadThresholdBps,
          formattedMeasured: "↑ \(rateStr)",
          formattedThreshold: thresholdStr,
          detailText: detailParts.joined(separator: " · ")
        )
      )
    }

    return triggers.sorted { $0.kind.sortOrder < $1.kind.sortOrder }
  }

  /// 基于已命中的触发维度（可由冷却过滤后传入）与可选进程 Top 快照构建完整中文告警信息。
  public static func buildEvaluation(
    triggers: [PulseAnomalyTrigger],
    top: PulseTop? = nil
  ) -> PulseAlertEvaluation? {
    let sorted = triggers.sorted { $0.kind.sortOrder < $1.kind.sortOrder }
    guard !sorted.isEmpty else { return nil }

    let kinds = Set(sorted.map(\.kind))
    let offenders = extractTopOffenders(kinds: kinds, top: top)
    let title = buildTitle(triggers: sorted)
    let summary = buildSummary(triggers: sorted, offenders: offenders)
    let suggestedTodo = buildSuggestedTodoTitle(triggers: sorted, offenders: offenders)

    return PulseAlertEvaluation(
      triggers: sorted,
      topOffenders: offenders,
      title: title,
      summary: summary,
      suggestedTodoTitle: suggestedTodo
    )
  }

  public static func evaluate(
    metrics: PulseLiveMetrics,
    config: PulseAlertConfiguration,
    top: PulseTop? = nil,
    deltaTxBytes: UInt64? = nil,
    windowSeconds: Double? = nil
  ) -> PulseAlertEvaluation? {
    let triggers = matchedTriggers(
      metrics: metrics,
      config: config,
      deltaTxBytes: deltaTxBytes,
      windowSeconds: windowSeconds
    )
    return buildEvaluation(triggers: triggers, top: top)
  }

  // MARK: - 文本与 Top 进程组装

  private static func coalitionKindRaw(_ kind: PulseCoalitionKind) -> String {
    switch kind {
    case .app: return "app"
    case .xpc: return "xpc"
    case .java: return "java"
    case .process: return "process"
    }
  }

  private static func extractTopOffenders(kinds: Set<PulseAnomalyKind>, top: PulseTop?) -> [PulseTopOffender] {
    guard let top else { return [] }
    var result: [PulseTopOffender] = []
    var seenIDs = Set<String>()

    if kinds.contains(.cpu) {
      var cpuCandidates: [PulseTopOffender] = []
      for item in top.cpu {
        let pct = item.cpuPercent ?? 0
        guard pct >= 0.5 else { continue }
        let metric = String(format: "CPU %.1f%%", locale: posixLocale, pct)
        cpuCandidates.append(
          PulseTopOffender(
            id: item.id,
            displayName: item.displayName,
            metricText: metric,
            processCount: item.processCount,
            bundlePath: item.bundlePath,
            kindRaw: coalitionKindRaw(item.kind),
            cpuPercent: pct,
            memoryBytes: item.footprintBytes > 0 ? item.footprintBytes : nil
          )
        )
      }
      if let invisible = top.invisibleCPUPercent, invisible >= 5.0 {
        let metric = String(format: "CPU %.1f%%", locale: posixLocale, invisible)
        cpuCandidates.append(
          PulseTopOffender(
            id: "system:kernel_and_root",
            displayName: "系统与内核守护进程",
            metricText: metric,
            processCount: 1,
            bundlePath: nil,
            kindRaw: "system",
            cpuPercent: invisible,
            memoryBytes: nil
          )
        )
      }
      cpuCandidates.sort { ($0.cpuPercent ?? 0) > ($1.cpuPercent ?? 0) }
      for candidate in cpuCandidates.prefix(4) where seenIDs.insert(candidate.id).inserted {
        result.append(candidate)
      }
    }

    if kinds.contains(.memory) || (result.isEmpty && kinds.contains(.upload)) {
      for item in top.memory.prefix(4) where item.footprintBytes > 0 {
        if result.count >= 5 { break }
        if seenIDs.insert(item.id).inserted {
          let metric = "内存 \(PulseFormat.bytes(item.footprintBytes))"
          result.append(
            PulseTopOffender(
              id: item.id,
              displayName: item.displayName,
              metricText: metric,
              processCount: item.processCount,
              bundlePath: item.bundlePath,
              kindRaw: coalitionKindRaw(item.kind),
              cpuPercent: item.cpuPercent,
              memoryBytes: item.footprintBytes
            )
          )
        }
      }
    }

    if result.isEmpty {
      for item in top.cpu.prefix(3) {
        if let pct = item.cpuPercent, pct >= 0.5, seenIDs.insert(item.id).inserted {
          let metric = String(format: "CPU %.1f%%", locale: posixLocale, pct)
          result.append(
            PulseTopOffender(
              id: item.id,
              displayName: item.displayName,
              metricText: metric,
              processCount: item.processCount,
              bundlePath: item.bundlePath,
              kindRaw: coalitionKindRaw(item.kind),
              cpuPercent: pct,
              memoryBytes: item.footprintBytes > 0 ? item.footprintBytes : nil
            )
          )
        }
      }
    }

    return Array(result.prefix(4))
  }

  private static func buildTitle(triggers: [PulseAnomalyTrigger]) -> String {
    if triggers.count == 1, let only = triggers.first {
      switch only.kind {
      case .cpu:
        return "CPU 负载异常（\(only.formattedMeasured)）"
      case .memory:
        return "内存占用异常（\(only.formattedMeasured)）"
      case .upload:
        return "上传流量异常（\(only.formattedMeasured)）"
      }
    }
    let names = triggers.map { $0.kind.displayName }.joined(separator: "、")
    let values = triggers.map { trigger in
      switch trigger.kind {
      case .cpu: return "CPU \(trigger.formattedMeasured)"
      case .memory: return "内存 \(trigger.formattedMeasured)"
      case .upload: return trigger.formattedMeasured
      }
    }.joined(separator: " · ")
    return "\(names)异常（\(values)）"
  }

  private static func buildSummary(
    triggers: [PulseAnomalyTrigger],
    offenders: [PulseTopOffender]
  ) -> String {
    let clauses: [String] = triggers.map { trigger in
      switch trigger.kind {
      case .cpu:
        return "CPU 使用率达 \(trigger.formattedMeasured)（阈值 \(trigger.formattedThreshold)，\(trigger.detailText)）"
      case .memory:
        return "内存占用达 \(trigger.formattedMeasured)（阈值 \(trigger.formattedThreshold)，\(trigger.detailText)）"
      case .upload:
        return "网络上传达 \(trigger.formattedMeasured)（阈值 \(trigger.formattedThreshold)，\(trigger.detailText)）"
      }
    }
    var body = "后台定时巡检命中机能阈值：" + clauses.joined(separator: "；") + "。"
    if !offenders.isEmpty {
      let topText = offenders.map(\.compactDescription).joined(separator: "、")
      body += "当前高占用进程：\(topText)。"
    }
    return body
  }

  private static func buildSuggestedTodoTitle(
    triggers: [PulseAnomalyTrigger],
    offenders: [PulseTopOffender]
  ) -> String {
    let primaryAppOffender = offenders.first(where: { $0.kindRaw != "system" }) ?? offenders.first
    let primaryLabel = primaryAppOffender.map { item -> String in
      if let pct = item.cpuPercent, triggers.contains(where: { $0.kind == .cpu }) {
        return "\(item.displayName) \(String(format: "%.0f%%", pct))"
      }
      return item.displayName
    }
    if triggers.count == 1, let only = triggers.first {
      switch only.kind {
      case .cpu:
        if let primaryLabel {
          return "【机能异常】排查 CPU 负载过高（\(only.formattedMeasured)，\(primaryLabel)）"
        }
        return "【机能异常】排查 CPU 负载过高（\(only.formattedMeasured)）"
      case .memory:
        if let primaryName = primaryAppOffender?.displayName {
          return "【机能异常】排查内存占用过高（\(only.formattedMeasured)，\(primaryName)）"
        }
        return "【机能异常】排查内存占用过高（\(only.formattedMeasured)）"
      case .upload:
        return "【机能异常】排查后台上传流量异常（\(only.formattedMeasured)）"
      }
    }
    let summaryValues = triggers.map { trigger in
      switch trigger.kind {
      case .cpu: return "CPU \(trigger.formattedMeasured)"
      case .memory: return "内存 \(trigger.formattedMeasured)"
      case .upload: return trigger.formattedMeasured
      }
    }.joined(separator: " / ")
    return "【机能异常】排查系统资源异常（\(summaryValues)）"
  }

  public static func formatPercentThreshold(_ value: Double) -> String {
    if abs(value.rounded() - value) < 0.05 {
      return "\(Int(value.rounded()))%"
    }
    return String(format: "%.1f%%", locale: posixLocale, value)
  }

  public static func formatUploadThresholdMBps(_ mbps: Double) -> String {
    let bps = mbps * 1_048_576.0
    return "\(PulseFormat.rate(bps))/s"
  }
}
