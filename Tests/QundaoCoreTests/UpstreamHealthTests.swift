import XCTest
@testable import QundaoCore

final class UpstreamHealthTests: XCTestCase {
  func testKindMetadataAndDetectionPolicy() {
    XCTAssertEqual(UpstreamKind.allCases, [.alpha, .mail, .summary, .decision])

    XCTAssertEqual(UpstreamKind.alpha.displayName, "消息来源 · Alpha")
    XCTAssertEqual(UpstreamKind.mail.displayName, "邮件来源 · Apple Mail")
    XCTAssertEqual(UpstreamKind.summary.displayName, "摘要模型 · OpenAI Responses")
    XCTAssertEqual(UpstreamKind.decision.displayName, "决策模型 · Jev")

    XCTAssertEqual(UpstreamKind.alpha.shortName, "消息")
    XCTAssertEqual(UpstreamKind.mail.shortName, "邮件")
    XCTAssertEqual(UpstreamKind.summary.shortName, "摘要")
    XCTAssertEqual(UpstreamKind.decision.shortName, "决策")

    XCTAssertEqual(UpstreamKind.alpha.detectionPolicy, .activeProbe)
    XCTAssertEqual(UpstreamKind.mail.detectionPolicy, .activeProbe)
    XCTAssertEqual(UpstreamKind.summary.detectionPolicy, .passiveOnly)
    XCTAssertEqual(UpstreamKind.decision.detectionPolicy, .passiveOnly)
  }

  func testIssueIdentityAndCodableRoundTrip() throws {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let retry = now.addingTimeInterval(30)
    let issue = UpstreamIssue(kind: .mail, shortStatus: "未运行", reason: "Apple Mail 未启动", occurredAt: now, retryAt: retry)
    XCTAssertEqual(issue.id, .mail)
    let decoded = try JSONDecoder().decode(UpstreamIssue.self, from: JSONEncoder().encode(issue))
    XCTAssertEqual(decoded, issue)
  }

  func testMailActiveProbeGatingAndCompactLabels() {
    let mailNotRunning = UpstreamIssue(kind: .mail, shortStatus: "未运行", reason: "Apple「邮件」尚未打开")
    let mailNotOpened = UpstreamIssue(kind: .mail, shortStatus: "未打开", reason: "邮件应用未打开")
    let mailUnauthorized = UpstreamIssue(kind: .mail, shortStatus: "自动化未授权", reason: "请在隐私与安全性中开启自动化权限")
    let mailPermission = UpstreamIssue(kind: .mail, shortStatus: "权限被拒", reason: "缺少 AppleEvents 权限")
    let mailTimeout = UpstreamIssue(kind: .mail, shortStatus: "探测超时", reason: "osascript 响应超时")

    // mailEnabled 为 false 时忽略 mail 异常
    let disabledMail = UpstreamHealth(mail: mailNotRunning, mailEnabled: false)
    XCTAssertFalse(disabledMail.hasIssue)
    XCTAssertTrue(disabledMail.activeIssues.isEmpty)
    XCTAssertNil(disabledMail.compactLabel)

    // mailEnabled 为 true 时按 shortStatus 精确映射刘海紧凑标签
    let notRunningHealth = UpstreamHealth(mail: mailNotRunning, mailEnabled: true, probingMail: true)
    XCTAssertTrue(notRunningHealth.hasIssue)
    XCTAssertTrue(notRunningHealth.probingMail)
    XCTAssertEqual(notRunningHealth.compactLabel, "邮件未开")
    XCTAssertTrue(notRunningHealth.accessibilitySummary.contains("邮件来源 · Apple Mail：未运行"))

    XCTAssertEqual(UpstreamHealth(mail: mailNotOpened, mailEnabled: true).compactLabel, "邮件未开")
    XCTAssertEqual(UpstreamHealth(mail: mailUnauthorized, mailEnabled: true).compactLabel, "邮件未授权")
    XCTAssertEqual(UpstreamHealth(mail: mailPermission, mailEnabled: true).compactLabel, "邮件未授权")
    XCTAssertEqual(UpstreamHealth(mail: mailTimeout, mailEnabled: true).compactLabel, "邮件断开")
  }

  func testActiveIssuesOrderingDecisionToggleAndLabels() {
    let alphaIssue = UpstreamIssue(kind: .alpha, shortStatus: "推送断开", reason: "SSE 中断")
    let mailIssue = UpstreamIssue(kind: .mail, shortStatus: "未运行", reason: "Apple Mail 未启动")
    let summaryIssue = UpstreamIssue(kind: .summary, shortStatus: "超时", reason: "请求超时")
    let decisionIssue = UpstreamIssue(kind: .decision, shortStatus: "回退本地", reason: "服务不可用")

    let healthy = UpstreamHealth()
    XCTAssertFalse(healthy.hasIssue)
    XCTAssertTrue(healthy.activeIssues.isEmpty)
    XCTAssertNil(healthy.compactLabel)
    XCTAssertEqual(healthy.accessibilitySummary, "上游连接正常")

    // decision 未启用时忽略 decision 异常
    let disabledDecision = UpstreamHealth(decision: decisionIssue, decisionEnabled: false)
    XCTAssertFalse(disabledDecision.hasIssue)
    XCTAssertTrue(disabledDecision.activeIssues.isEmpty)
    XCTAssertNil(disabledDecision.compactLabel)

    // 单项异常
    let alphaOnly = UpstreamHealth(alpha: alphaIssue)
    XCTAssertTrue(alphaOnly.hasIssue)
    XCTAssertEqual(alphaOnly.compactLabel, "消息断开")
    XCTAssertTrue(alphaOnly.accessibilitySummary.contains("消息来源 · Alpha"))
    XCTAssertTrue(alphaOnly.accessibilitySummary.contains("推送断开"))

    let summaryOnly = UpstreamHealth(summary: summaryIssue)
    XCTAssertEqual(summaryOnly.compactLabel, "摘要断开")

    let decisionOnly = UpstreamHealth(decision: decisionIssue, decisionEnabled: true)
    XCTAssertEqual(decisionOnly.compactLabel, "决策断开")

    // 两项异常（alpha + mail）
    let alphaAndMail = UpstreamHealth(alpha: alphaIssue, mail: mailIssue, mailEnabled: true)
    XCTAssertEqual(alphaAndMail.activeIssues.map(\.kind), [.alpha, .mail])
    XCTAssertEqual(alphaAndMail.compactLabel, "2项断开")

    // 两项异常（alpha + summary，忽略未启用的 mail 与 decision）
    let twoIssues = UpstreamHealth(
      alpha: alphaIssue,
      mail: mailIssue,
      summary: summaryIssue,
      decision: decisionIssue,
      mailEnabled: false,
      decisionEnabled: false
    )
    XCTAssertEqual(twoIssues.activeIssues.map(\.kind), [.alpha, .summary])
    XCTAssertEqual(twoIssues.compactLabel, "2项断开")

    // 四项全部异常（严格按 alpha -> mail -> summary -> decision 排序，>=3 项统一显示“上游全断”）
    let allDown = UpstreamHealth(
      alpha: alphaIssue,
      mail: mailIssue,
      summary: summaryIssue,
      decision: decisionIssue,
      mailEnabled: true,
      decisionEnabled: true
    )
    XCTAssertEqual(allDown.activeIssues.map(\.kind), [.alpha, .mail, .summary, .decision])
    XCTAssertEqual(allDown.compactLabel, "上游全断")
    XCTAssertTrue(allDown.accessibilitySummary.contains("4项"))
    XCTAssertTrue(allDown.accessibilitySummary.contains("消息来源 · Alpha"))
    XCTAssertTrue(allDown.accessibilitySummary.contains("邮件来源 · Apple Mail"))
    XCTAssertTrue(allDown.accessibilitySummary.contains("摘要模型 · OpenAI Responses"))
    XCTAssertTrue(allDown.accessibilitySummary.contains("决策模型 · Jev"))
  }
}
