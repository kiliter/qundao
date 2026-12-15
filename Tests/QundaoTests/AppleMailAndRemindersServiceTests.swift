import AppKit
import Foundation
import QundaoCore
import SwiftUI
import XCTest
@testable import Qundao

final class AppleMailAndRemindersServiceTests: XCTestCase {
  func testAppleMailAccountNamesAndRecentHeadersDelimiterParsingDeduplicationAndOrdering() {
    let rs = AppleMailScriptSource.recordSeparator
    let us = AppleMailScriptSource.unitSeparator

    // 1. 账户列表分隔符解析：去空白、跳过空项、保序去重
    let rawAccounts = "\n  工作邮箱 (iCloud) \(rs)\(rs) 企业邮箱 \(rs) 工作邮箱 (iCloud) \(rs)   \n"
    XCTAssertEqual(
      AppleMailScriptSource.parseAccountNamesOutput(rawAccounts),
      ["工作邮箱 (iCloud)", "企业邮箱"]
    )
    XCTAssertTrue(AppleMailScriptSource.parseAccountNamesOutput("  \n ").isEmpty)

    // 2. 近期邮件头分隔符解析：尖括号归一、控制字符清洗、同账户去重、cutoff 过滤、同秒按 messageID 排序与 limit 截断
    let now = Date(timeIntervalSince1970: 1_765_800_000)
    let cutoff = now.addingTimeInterval(-3_600) // 仅保留最近 1 小时（age <= 3601s）

    let rowNewerTieB = ["<z-tie@corp.com>", "工作邮箱", "INBOX", "周敏 <zhou@corp.com>", "同秒主题 B\r\n换行清洗", "120"]
      .joined(separator: us)
    let rowNewerTieA = ["  <a-tie@corp.com> ", "工作邮箱", "", "\"李工\" <li@corp.com>", "", "120"]
      .joined(separator: us)
    let rowDuplicateA = ["a-tie@corp.com", "工作邮箱", "INBOX", "重复发件人 <dup@corp.com>", "重复应被丢弃", "60"]
      .joined(separator: us)
    let rowSameIDOtherAccount = ["<a-tie@corp.com>", "备份邮箱", "收件箱", "<backup@corp.com>", "跨账户同 ID 应保留", "300"]
      .joined(separator: us)
    let rowTooOld = ["<old@corp.com>", "工作邮箱", "INBOX", "历史 <old@corp.com>", "超期邮件", "7200"]
      .joined(separator: us)
    let rowMalformedShort = ["only-two-fields", "工作邮箱"].joined(separator: us)
    let rowEmptyMessageID = [" < > ", "工作邮箱", "INBOX", "a@b.com", "空 ID", "10"].joined(separator: us)

    let rawHeaders = [
      rowNewerTieB,
      rowNewerTieA,
      rowDuplicateA,
      rowSameIDOtherAccount,
      rowTooOld,
      rowMalformedShort,
      rowEmptyMessageID,
    ].joined(separator: rs)

    let parsedAll = AppleMailScriptSource.parseRecentHeadersOutput(
      rawHeaders,
      capturedNow: now,
      cutoffDate: cutoff,
      limit: 10
    )
    XCTAssertEqual(parsedAll.count, 3)
    XCTAssertEqual(parsedAll.map(\.messageID), ["a-tie@corp.com", "z-tie@corp.com", "a-tie@corp.com"])
    XCTAssertEqual(parsedAll.map(\.accountName), ["工作邮箱", "工作邮箱", "备份邮箱"])

    // 校验默认值填充与控制字符清洗
    XCTAssertEqual(parsedAll[0].mailboxName, "INBOX")
    XCTAssertEqual(parsedAll[0].senderName, "李工")
    XCTAssertEqual(parsedAll[0].senderEmail, "li@corp.com")
    XCTAssertEqual(parsedAll[0].subject, "（无主题）")

    XCTAssertEqual(parsedAll[1].subject, "同秒主题 B  换行清洗")
    XCTAssertEqual(parsedAll[2].senderName, "backup")
    XCTAssertEqual(parsedAll[2].senderEmail, "backup@corp.com")

    // 校验 limit 截断
    let limited = AppleMailScriptSource.parseRecentHeadersOutput(
      rawHeaders,
      capturedNow: now,
      cutoffDate: cutoff,
      limit: 2
    )
    XCTAssertEqual(limited.count, 2)
  }

  func testAppleMailParseSenderFormatsQuotesDisplayNamesBareEmailsAndFallbacks() {
    let standard = AppleMailScriptSource.parseSender("  周敏 (财务BP) <zhoumin@corp.example.com> ")
    XCTAssertEqual(standard.name, "周敏 (财务BP)")
    XCTAssertEqual(standard.email, "zhoumin@corp.example.com")

    let quoted = AppleMailScriptSource.parseSender("\"张嘉林\" <zhang@corp.example.com>")
    XCTAssertEqual(quoted.name, "张嘉林")
    XCTAssertEqual(quoted.email, "zhang@corp.example.com")

    let angleOnly = AppleMailScriptSource.parseSender("  <alerts@monitoring.example.com> ")
    XCTAssertEqual(angleOnly.name, "alerts")
    XCTAssertEqual(angleOnly.email, "alerts@monitoring.example.com")

    let bareEmail = AppleMailScriptSource.parseSender("'devops@corp.example.com'")
    XCTAssertEqual(bareEmail.name, "devops")
    XCTAssertEqual(bareEmail.email, "devops@corp.example.com")

    let nameOnly = AppleMailScriptSource.parseSender("内部公告系统")
    XCTAssertEqual(nameOnly.name, "内部公告系统")
    XCTAssertEqual(nameOnly.email, "")

    let blank = AppleMailScriptSource.parseSender("   \n\t ")
    XCTAssertEqual(blank.name, "未知发件人")
    XCTAssertEqual(blank.email, "")
  }

  func testAppleMailProbeAndOSAScriptErrorClassificationMatrix() async {
    // 1. translateOSAScriptError + classifyProbeError 错误码分类矩阵
    let err1743 = AppleMailScriptSource.translateOSAScriptError(
      "execution error: Not authorized to send Apple events to Mail. (-1743)",
      status: 1
    )
    if case .permissionDenied(let msg) = TestMockMailSource.classifyProbeError(err1743) {
      XCTAssertTrue(msg.contains("自动化权限"))
    } else {
      XCTFail("-1743 必须归类为 .permissionDenied")
    }

    let err600 = AppleMailScriptSource.translateOSAScriptError(
      "execution error: Application isn’t running. (-600)",
      status: 1
    )
    XCTAssertEqual(TestMockMailSource.classifyProbeError(err600), .notRunning)
    XCTAssertEqual(
      TestMockMailSource.classifyProbeError(AppFailure.message("Mail error (-600)")),
      .notRunning
    )

    let emptyStderrErr = AppleMailScriptSource.translateOSAScriptError("", status: 2)
    if case .probeFailed(let msg) = TestMockMailSource.classifyProbeError(emptyStderrErr) {
      XCTAssertTrue(msg.contains("退出码 2"))
    } else {
      XCTFail("未知非零退出码应归类为 .probeFailed")
    }

    // 2. MailSourceProtocol.probe() 异步状态流转
    let mock = TestMockMailSource(isRunning: false, accounts: ["iCloud"])
    let notRunningResult = await mock.probe()
    XCTAssertEqual(notRunningResult, .notRunning)

    mock.isRunning = true
    let authorizedResult = await mock.probe()
    XCTAssertEqual(authorizedResult, .runningAndAuthorized(accounts: ["iCloud"]))

    mock.accountFetchErrorMessage = "Not authorized (-1743)"
    let deniedResult = await mock.probe()
    if case .permissionDenied = deniedResult {
    } else {
      XCTFail("运行中遇 -1743 探活应返回 .permissionDenied")
    }

    mock.accountFetchErrorMessage = "Application isn't running (-600)"
    let exitedResult = await mock.probe()
    XCTAssertEqual(exitedResult, .notRunning)
  }

  func testReminderURLHelperAndColorHexConversionEdgeCases() {
    XCTAssertNil(ReminderURLHelper.parseURL("   \n "))

    let encodedMail = ReminderURLHelper.parseURL("message://%3Cabc-123@corp.example.com%3E")
    XCTAssertEqual(encodedMail?.scheme, "message")

    let unescapedMail = ReminderURLHelper.parseURL("  message://<id with space@corp.example.com> ")
    XCTAssertEqual(unescapedMail?.absoluteString, "message://%3Cid%20with%20space@corp.example.com%3E")

    let wechatDeepLink = ReminderURLHelper.parseURL("qundao://wechat?account=a&group=g%40chatroom&record=r1")
    XCTAssertEqual(wechatDeepLink?.scheme, "qundao")

    let bareDomain = ReminderURLHelper.parseURL("docs.example.com/spec/v2")
    XCTAssertEqual(bareDomain?.absoluteString, "https://docs.example.com/spec/v2")

    // 颜色十六进制往返与非法值兜底
    for (_, hex) in ReminderColorPalette.presetColors {
      let cg = ReminderColorPalette.cgColor(from: hex)
      XCTAssertEqual(hexString(from: cg), hex)
      _ = Color(hexString: hex)
    }
    XCTAssertEqual(hexString(from: nil), "#0B6BCB")
    XCTAssertEqual(hexString(from: ReminderColorPalette.cgColor(from: "invalid")), "#E60012")
  }
}
