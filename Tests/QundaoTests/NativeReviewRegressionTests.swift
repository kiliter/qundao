import Foundation
import QundaoCore
import XCTest
@testable import Qundao

final class NotificationRoutingTests: XCTestCase {
  func testOldAccountNotificationCannotOpenItsTranscriptAfterSwitchingAccounts() {
    let old = attention(account: "account-a")
    let current = attention(account: "account-b")
    XCTAssertNil(NotificationRouting.attention(id: old.id, records: [old, current], accountID: "account-b"))
    XCTAssertEqual(NotificationRouting.attention(id: current.id, records: [old, current], accountID: "account-b"), current)
    XCTAssertNil(NotificationRouting.attention(id: old.id, records: [old], accountID: ""))
    XCTAssertNil(NotificationRouting.attention(id: nil, records: [old], accountID: "account-a"))
  }

  private func attention(account: String) -> Attention {
    Attention(message: Message(id: "m1", accountID: account, groupID: "group", senderID: "peer",
      sender: "测试同事", text: "合成通知正文", timestamp: 1), groupName: "测试群", title: "找你",
      reason: "合成命中", definite: true)
  }
}

final class LogBrowserTests: XCTestCase {
  @MainActor
  func testResumingSubscriptionKeepsHistoryPageAndSelectedDetail() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = DiagnosticLogStore(directory: directory)
    for index in 0..<4 { try archive.append(record(index)) }
    let browser = LogBrowser(archive: archive)
    browser.pageSize = 2
    await browser.first()
    await browser.next()
    let selected = browser.selected?.id
    let rows = browser.rows.map(\.id)
    try archive.append(record(4))

    let subscription = Task { await browser.observeUpdates() }
    await eventually { browser.latestRevision == archive.revision }
    XCTAssertEqual(browser.pageIndex, 1)
    XCTAssertEqual(browser.rows.map(\.id), rows)
    XCTAssertEqual(browser.selected?.id, selected)
    XCTAssertTrue(browser.hasNewRecords)
    subscription.cancel()
    await subscription.value
  }

  @MainActor
  func testResumingPausedLiveReadingDoesNotRefreshUntilRequested() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = DiagnosticLogStore(directory: directory)
    try archive.append(record(0))
    let browser = LogBrowser(archive: archive)
    await browser.first()
    let selected = browser.selected?.id
    browser.live = false
    try archive.append(record(1))

    let subscription = Task { await browser.observeUpdates() }
    await eventually { browser.latestRevision == archive.revision }
    XCTAssertEqual(browser.rows.count, 1)
    XCTAssertEqual(browser.selected?.id, selected)
    XCTAssertTrue(browser.hasNewRecords)
    subscription.cancel()
    await subscription.value
  }

  @MainActor
  func testLiveLatestPageRefreshesButKeepsChosenDetailAndCancellationStopsUpdates() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = DiagnosticLogStore(directory: directory)
    try archive.append(record(0))
    let browser = LogBrowser(archive: archive)
    await browser.first()
    let selected = browser.selected?.id
    browser.choose(selected)
    let subscription = Task { await browser.observeUpdates() }
    try archive.append(record(1))
    await eventually { browser.rows.count == 2 }
    XCTAssertEqual(browser.selected?.id, selected)
    XCTAssertFalse(browser.following)
    subscription.cancel()
    await subscription.value
    try archive.append(record(2))
    XCTAssertEqual(browser.rows.count, 2)
  }

  @MainActor
  func testErrorFilterCorrelationTraceAndSearchKeepRawPageRowsIntact() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let archive = DiagnosticLogStore(directory: directory)

    let sharedCorrelation = "corr-trace-9988"
    try archive.append(
      DiagnosticRecord(
        category: .cpa,
        event: "摘要请求已发送",
        correlationID: sharedCorrelation,
        scope: "https://api.openai.com/v1/responses",
        input: "{\"model\":\"gpt-5.4\"}"
      )
    )
    try archive.append(
      DiagnosticRecord(
        category: .cpa,
        event: "摘要响应完成",
        correlationID: sharedCorrelation,
        scope: "https://api.openai.com/v1/responses",
        output: "{\"relevant\":true}",
        durationMS: 1240,
        statusCode: 200
      )
    )
    try archive.append(
      DiagnosticRecord(
        category: .jev,
        event: "决策请求限流",
        correlationID: "corr-err-429",
        scope: "https://openrouter.ai/api/v1/decisions",
        error: "Rate limit exceeded",
        durationMS: 320,
        statusCode: 429
      )
    )
    try archive.append(
      DiagnosticRecord(
        category: .runtime,
        event: "后台机能巡检正常",
        correlationID: "corr-runtime-1",
        output: "CPU 24% · 内存 61%"
      )
    )

    let browser = LogBrowser(archive: archive)
    await browser.first()

    XCTAssertEqual(browser.rows.count, 4)
    XCTAssertEqual(browser.filteredRows.count, 4)
    XCTAssertEqual(browser.pageErrorCount, 1)

    // 1. 仅看异常筛选：精准命中 HTTP 429 / error 非空记录，且不破坏底层分页 rows
    browser.onlyErrors = true
    XCTAssertEqual(browser.filteredRows.count, 1)
    XCTAssertEqual(browser.filteredRows.first?.correlationID, "corr-err-429")
    XCTAssertEqual(browser.rows.count, 4)

    // 2. 清除本地筛选后按关联编号一键筛选同链路成对请求/响应，再次点击自动取消筛选
    browser.clearLocalFilters()
    XCTAssertFalse(browser.hasActiveLocalFilter)
    browser.filterByCorrelation(sharedCorrelation)
    XCTAssertEqual(browser.filteredRows.count, 2)
    XCTAssertTrue(browser.filteredRows.allSatisfy { $0.correlationID == sharedCorrelation })

    browser.filterByCorrelation(sharedCorrelation)
    XCTAssertEqual(browser.searchQuery, "")
    XCTAssertEqual(browser.filteredRows.count, 4)

    // 3. 搜索运行事件短详情与 HTTP 状态码
    browser.searchQuery = "机能巡检"
    XCTAssertEqual(browser.filteredRows.count, 1)
    XCTAssertEqual(browser.filteredRows.first?.category, .runtime)

    browser.searchQuery = "429"
    XCTAssertEqual(browser.filteredRows.count, 1)
    XCTAssertEqual(browser.filteredRows.first?.event, "决策请求限流")
  }

  private func record(_ index: Int) -> DiagnosticRecord {
    DiagnosticRecord(category: .runtime, event: "合成日志 \(index)")
  }

  @MainActor private func eventually(_ condition: () -> Bool, file: StaticString = #filePath,
                                     line: UInt = #line) async {
    for _ in 0..<100 {
      if condition() { return }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("等待日志状态更新超时", file: file, line: line)
  }
}
