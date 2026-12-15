import Foundation
import QundaoCore

/// 刘海展示的处理阶段。只描述当前账号白名单内的工作，不包含任何聊天正文。
enum IslandPhase: Equatable {
  case paused, idle, buffering, waiting, retrying, judging, loading, summarizing, attention
  /// 收起态是否加宽以显示阶段标签。
  var isActive: Bool { self != .idle && self != .paused }
}

/// 单群摘要进度：读取 Alpha 全部未读 → 第 n 次 CPA 请求（分段时多次）。
struct SummaryProgress: Equatable {
  var group: String
  var groupName: String
  var loading = true
  var messages = 0
  var requests = 0
  var stage = ""
}

struct IslandActivity: Equatable {
  var phase: IslandPhase = .paused
  var buffer: BufferStatus = .empty
  /// 等待或正在 Jev 判断的批次（含退避中的批次）。
  var judgeBatches = 0
  var judging = false
  var judgingGroupName: String?
  var summaries: [SummaryProgress] = []
  var concurrency = 3
  var immediateWaiting = 0
  var periodicWaiting = 0
  var retryAt: Date?
}

private enum UpstreamStatusRegexes {
  static let httpStatusCodes: [NSRegularExpression] = [
    try! NSRegularExpression(pattern: "（([1-5][0-9]{2})）"),
    try! NSRegularExpression(pattern: "\\(([1-5][0-9]{2})\\)"),
    try! NSRegularExpression(pattern: "HTTP\\s+([1-5][0-9]{2})"),
  ]
}

extension AppStore {
  /// $O(1)$ 查询群名称并自动登记 `groupsRevision` 观察依赖。
  func groupName(_ id: String) -> String { group(for: id)?.name ?? "群聊" }

  /// 由工作循环与调度变化调用；值未变化时不写，避免刷新视图。
  func refreshActivity(now: Date = Date()) {
    let account = preferences.accountID
    let buffer = running ? (snapshot.realtimeBuffer ?? RealtimeBuffer())
      .status(account: account, capacity: preferences.bufferCapacity, interval: preferences.bufferInterval) : .empty
    let batches = running ? (snapshot.decisionBatches ?? []).filter { $0.scope.account == account && messageAdmission.allows($0.scope) } : []
    let jobs = summaries.state.jobs.values.filter { $0.scope.account == account && messageAdmission.allows($0.scope) }
    let activeKeys = Set(summaries.active.keys)
    // 已结束的任务清除进度，避免残留“正在更新”。
    for key in summaryProgress.keys where !activeKeys.contains(key) { summaryProgress[key] = nil }
    let waiting = jobs.filter { !$0.running && activeKeys.contains($0.id) == false }
    let threshold = now.addingTimeInterval(0.5)
    let retries = (waiting.map(\.retryAt) + batches.map(\.retryAt)).filter { $0 > threshold }

    var next = IslandActivity()
    next.buffer = buffer
    next.judgeBatches = batches.count
    next.judging = jevJudging != nil
    next.judgingGroupName = jevJudging.map(groupName)
    next.summaries = activeKeys.sorted().compactMap { summaryProgress[$0] }
    next.concurrency = preferences.concurrentSummaries
    next.immediateWaiting = waiting.filter { $0.sources.contains(.immediate) }.count
    next.periodicWaiting = waiting.count - next.immediateWaiting
    next.retryAt = retries.min()
    let ready = batches.contains { $0.retryAt <= now }
    if !running { next.phase = .paused }
    else if let flash = attentionFlashAt, now.timeIntervalSince(flash) < 1.6 { next.phase = .attention }
    else if next.summaries.contains(where: { !$0.loading }) { next.phase = .summarizing }
    else if !next.summaries.isEmpty || !activeKeys.isEmpty { next.phase = .loading }
    else if next.judging || (ready && preferences.usesJev) { next.phase = .judging }
    else if !buffer.isEmpty { next.phase = .buffering }
    else if next.immediateWaiting + next.periodicWaiting > 0, next.retryAt == nil { next.phase = .waiting }
    else if next.retryAt != nil { next.phase = .retrying }
    else { next.phase = .idle }
    if activity != next { activity = next }
  }

  func summaryStarted(_ scope: ConversationScope) {
    summaryProgress[scope.key] = SummaryProgress(group: scope.group, groupName: groupName(scope.group))
    refreshActivity()
  }

  func summaryLoaded(_ unread: UnreadSnapshot) {
    guard summaryProgress[unread.scope.key] != nil else { return }
    summaryProgress[unread.scope.key]?.loading = false
    summaryProgress[unread.scope.key]?.messages = unread.messages.count
    refreshActivity()
  }

  func summaryRequest(_ scope: ConversationScope, stage: String) {
    guard summaryProgress[scope.key] != nil else { return }
    summaryProgress[scope.key]?.requests += 1
    summaryProgress[scope.key]?.stage = stage
    refreshActivity()
  }

  func markAttentionArrived() {
    attentionFlashAt = Date()
    refreshActivity()
  }

  // MARK: - 上游连接健康状态（仅本机 Alpha 与 Apple Mail 允许主动探活，摘要与决策严格被动感知）

  func recordUpstreamIssue(_ kind: UpstreamKind, shortStatus: String, reason: String, retryAt: Date? = nil) {
    let trimmedStatus = shortStatus.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimmedReason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
    let existing: UpstreamIssue?
    switch kind {
    case .alpha: existing = upstreamHealth.alpha
    case .mail: existing = upstreamHealth.mail
    case .summary: existing = upstreamHealth.summary
    case .decision: existing = upstreamHealth.decision
    }
    if let existing,
       existing.shortStatus == trimmedStatus,
       existing.reason == trimmedReason,
       existing.retryAt == retryAt {
      return
    }
    let issue = UpstreamIssue(
      kind: kind,
      shortStatus: trimmedStatus,
      reason: trimmedReason,
      occurredAt: existing?.occurredAt ?? Date(),
      retryAt: retryAt
    )
    var next = upstreamHealth
    switch kind {
    case .alpha: next.alpha = issue
    case .mail: next.mail = issue
    case .summary: next.summary = issue
    case .decision: next.decision = issue
    }
    if next != upstreamHealth { upstreamHealth = next }
  }

  func clearUpstreamIssue(_ kind: UpstreamKind) {
    var next = upstreamHealth
    switch kind {
    case .alpha:
      alphaRESTFailure = nil
      alphaSSEFailure = nil
      guard next.alpha != nil else { return }
      next.alpha = nil
    case .mail:
      guard next.mail != nil else { return }
      next.mail = nil
    case .summary:
      lastSummaryFailedScope = nil
      guard next.summary != nil else { return }
      next.summary = nil
    case .decision:
      guard next.decision != nil else { return }
      next.decision = nil
    }
    if next != upstreamHealth { upstreamHealth = next }
  }

  func syncMailHealthState() {
    var next = upstreamHealth
    next.mailEnabled = mailStore.realtimeEnabled
    next.probingMail = mailStore.isProbingMail
    next.mail = mailStore.realtimeEnabled ? mailStore.mailIssue : nil
    if next != upstreamHealth { upstreamHealth = next }
  }

  func syncUpstreamConfigState() {
    let enabled = preferences.usesJev && !jevKey.isEmpty
    var next = upstreamHealth
    next.decisionEnabled = enabled
    if !enabled { next.decision = nil }
    next.mailEnabled = mailStore.realtimeEnabled
    next.probingMail = mailStore.isProbingMail
    next.mail = mailStore.realtimeEnabled ? mailStore.mailIssue : nil
    if next != upstreamHealth { upstreamHealth = next }
  }

  func setAlphaRESTFailure(_ error: Error?) {
    if let error {
      guard !Self.isCancellation(error) else { return }
      setAlphaRESTFailureMessage(error.localizedDescription, shortStatus: Self.classifyAlphaShortStatus(error))
    } else {
      alphaRESTFailure = nil
      reconcileAlphaHealth()
      ensureAlphaProbeIfNeeded()
    }
  }

  func setAlphaRESTFailureMessage(_ reason: String, shortStatus: String) {
    alphaRESTFailure = (shortStatus, reason)
    reconcileAlphaHealth()
    ensureAlphaProbeIfNeeded()
  }

  func setAlphaSSEFailure(_ error: Error?) {
    if let error {
      guard !Self.isCancellation(error) else { return }
      setAlphaSSEFailureMessage(error.localizedDescription)
    } else {
      alphaSSEFailure = nil
      reconcileAlphaHealth()
    }
  }

  func setAlphaSSEFailureMessage(_ reason: String) {
    alphaSSEFailure = ("推送断开", reason)
    reconcileAlphaHealth()
  }

  func reconcileAlphaHealth() {
    if let rest = alphaRESTFailure {
      recordUpstreamIssue(.alpha, shortStatus: rest.shortStatus, reason: rest.reason)
    } else if running, let sse = alphaSSEFailure {
      recordUpstreamIssue(.alpha, shortStatus: sse.shortStatus, reason: sse.reason)
    } else if upstreamHealth.alpha != nil {
      var next = upstreamHealth
      next.alpha = nil
      upstreamHealth = next
    }
  }

  func updateSummaryRetryAtIfMatching(scopeKey: String, retryAt: Date?) {
    guard lastSummaryFailedScope == scopeKey, let current = upstreamHealth.summary else { return }
    guard current.retryAt != retryAt else { return }
    var next = upstreamHealth
    next.summary = UpstreamIssue(
      kind: .summary,
      shortStatus: current.shortStatus,
      reason: current.reason,
      occurredAt: current.occurredAt,
      retryAt: retryAt
    )
    if next != upstreamHealth { upstreamHealth = next }
  }

  /// 统一指数退避时间计算（5s * 2^attempts，上限 300s），供摘要失败状态展示与 Jev 批次重试共用。
  static func exponentialRetryDate(attempts: Int, now: Date = Date()) -> Date {
    let clampedAttempts = max(1, min(attempts, 6))
    let delay = min(300.0, pow(2.0, Double(clampedAttempts)) * 5.0)
    return now.addingTimeInterval(delay)
  }

  static func extractHTTPStatusCode(from message: String) -> Int? {
    guard !message.isEmpty else { return nil }
    let fullRange = NSRange(message.startIndex..., in: message)
    for regex in UpstreamStatusRegexes.httpStatusCodes {
      guard let match = regex.firstMatch(in: message, range: fullRange),
            match.numberOfRanges > 1,
            let range = Range(match.range(at: 1), in: message),
            let code = Int(message[range]) else { continue }
      return code
    }
    return nil
  }

  static func isCancellation(_ error: Error) -> Bool {
    if Task.isCancelled || error is CancellationError { return true }
    if let urlError = error as? URLError, urlError.code == .cancelled { return true }
    let nsError = error as NSError
    return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
  }

  static func isTimeoutMessage(_ message: String) -> Bool {
    let lower = message.lowercased()
    return lower.contains("超时") || lower.contains("timed out") || lower.contains("timeout")
  }

  static func isTimeoutError(_ error: Error) -> Bool {
    if let urlError = error as? URLError, urlError.code == .timedOut { return true }
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain, nsError.code == NSURLErrorTimedOut { return true }
    return isTimeoutMessage(error.localizedDescription)
  }

  static func classifyAlphaShortStatus(_ error: Error) -> String {
    classifyAlphaShortStatus(message: error.localizedDescription, error: error)
  }

  static func classifyAlphaShortStatus(message: String, error: Error? = nil) -> String {
    if let code = extractHTTPStatusCode(from: message), code == 401 || code == 403 {
      return "鉴权失败"
    }
    if message.contains("未配置") || message.contains("请先保存 Alpha") {
      return "未配置"
    }
    if let error, isTimeoutError(error) {
      return "未连接"
    }
    return "未连接"
  }

  static func classifySummaryShortStatus(_ error: Error) -> String {
    classifySummaryShortStatus(message: error.localizedDescription, error: error)
  }

  static func classifySummaryShortStatus(message: String, error: Error? = nil) -> String {
    if let code = extractHTTPStatusCode(from: message) {
      if code == 401 || code == 403 { return "鉴权失败" }
      if code == 429 { return "限流" }
    }
    if let error, isTimeoutError(error) { return "超时" }
    if isTimeoutMessage(message) { return "超时" }
    return "连接异常"
  }

  static func classifyDecisionShortStatus(_ error: Error) -> String {
    let message = error.localizedDescription
    if let code = extractHTTPStatusCode(from: message) {
      if code == 401 || code == 403 { return "鉴权失败" }
      if code == 429 { return "限流" }
    }
    return "回退本地"
  }
}
