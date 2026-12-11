import Foundation

/// 上游探活策略：仅本机服务（Alpha 与 Apple Mail）允许主动探活，外部模型服务严禁定时主动探测以防封号或浪费额度。
public enum UpstreamDetectionPolicy: String, Codable, Sendable {
  case activeProbe
  case passiveOnly
}

/// 群岛依赖的四类上游服务。
public enum UpstreamKind: String, CaseIterable, Codable, Sendable, Identifiable {
  case alpha
  case mail
  case summary
  case decision

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .alpha: return "消息来源 · Alpha"
    case .mail: return "邮件来源 · Apple Mail"
    case .summary: return "摘要模型 · OpenAI Responses"
    case .decision: return "决策模型 · Jev"
    }
  }

  public var shortName: String {
    switch self {
    case .alpha: return "消息"
    case .mail: return "邮件"
    case .summary: return "摘要"
    case .decision: return "决策"
    }
  }

  public var detectionPolicy: UpstreamDetectionPolicy {
    switch self {
    case .alpha, .mail: return .activeProbe
    case .summary, .decision: return .passiveOnly
    }
  }
}

/// 单个上游服务的当前异常状态。
public struct UpstreamIssue: Equatable, Codable, Sendable, Identifiable {
  public var id: UpstreamKind { kind }
  public var kind: UpstreamKind
  public var shortStatus: String
  public var reason: String
  public var occurredAt: Date
  public var retryAt: Date?

  public init(
    kind: UpstreamKind,
    shortStatus: String,
    reason: String,
    occurredAt: Date = Date(),
    retryAt: Date? = nil
  ) {
    self.kind = kind
    self.shortStatus = shortStatus
    self.reason = reason
    self.occurredAt = occurredAt
    self.retryAt = retryAt
  }
}

/// 聚合上游连接健康快照，供 AppStore 与刘海界面共享。
public struct UpstreamHealth: Equatable, Sendable {
  public var alpha: UpstreamIssue?
  public var mail: UpstreamIssue?
  public var summary: UpstreamIssue?
  public var decision: UpstreamIssue?
  public var mailEnabled: Bool
  public var decisionEnabled: Bool
  public var probingAlpha: Bool
  public var probingMail: Bool

  public init(
    alpha: UpstreamIssue? = nil,
    mail: UpstreamIssue? = nil,
    summary: UpstreamIssue? = nil,
    decision: UpstreamIssue? = nil,
    mailEnabled: Bool = false,
    decisionEnabled: Bool = false,
    probingAlpha: Bool = false,
    probingMail: Bool = false
  ) {
    self.alpha = alpha
    self.mail = mail
    self.summary = summary
    self.decision = decision
    self.mailEnabled = mailEnabled
    self.decisionEnabled = decisionEnabled
    self.probingAlpha = probingAlpha
    self.probingMail = probingMail
  }

  /// 按 alpha -> mail -> summary -> decision 顺序返回当前生效的异常；未启用的邮件/决策通道不计入异常。
  public var activeIssues: [UpstreamIssue] {
    var issues: [UpstreamIssue] = []
    if let alpha { issues.append(alpha) }
    if mailEnabled, let mail { issues.append(mail) }
    if let summary { issues.append(summary) }
    if decisionEnabled, let decision { issues.append(decision) }
    return issues
  }

  public var hasIssue: Bool { !activeIssues.isEmpty }

  public var compactLabel: String? {
    let issues = activeIssues
    switch issues.count {
    case 0:
      return nil
    case 1:
      let issue = issues[0]
      if issue.kind == .mail {
        if issue.shortStatus.contains("未运行") || issue.shortStatus.contains("未打开") {
          return "邮件未开"
        }
        if issue.shortStatus.contains("权限") || issue.shortStatus.contains("授权") {
          return "邮件未授权"
        }
        return "邮件断开"
      }
      return "\(issue.kind.shortName)断开"
    case 2:
      return "2项断开"
    default:
      return "上游全断"
    }
  }

  public var accessibilitySummary: String {
    let issues = activeIssues
    guard !issues.isEmpty else { return "上游连接正常" }
    let details = issues.map { issue in
      let status = issue.shortStatus.trimmingCharacters(in: .whitespacesAndNewlines)
      return status.isEmpty ? issue.kind.displayName : "\(issue.kind.displayName)：\(status)"
    }.joined(separator: "；")
    return "上游连接异常（\(issues.count)项）：\(details)"
  }
}
