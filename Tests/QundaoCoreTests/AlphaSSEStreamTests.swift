import Foundation
import SQLite3
import XCTest
@testable import QundaoCore

final class AlphaSSEStreamTests: XCTestCase {
  override func setUp() {
    super.setUp()
    CoreTestURLProtocol.reset()
  }

  override func tearDown() {
    CoreTestURLProtocol.reset()
    super.tearDown()
  }

  func testAlphaClientStreamDeliversEventsAcrossLFAndCRLFBlankLinesAndSplitByteChunks() async throws {
    let token = "synthetic-sse-token"
    let account = "acc-live"

    CoreTestURLProtocol.streamResponder = { request, sink in
      XCTAssertEqual(request.url?.path, "/api/v1/push/messages")
      XCTAssertEqual(request.httpMethod, "POST")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
      let body = try CoreTestHTTP.readJSONObject(request)
      XCTAssertEqual(body["accountId"] as? String, account)

      sink.sendHeader(statusCode: 200, headers: ["Content-Type": "text/event-stream"])

      // 1. 注释心跳 + 标准 \n\n 空行分隔事件（故意在中文 UTF-8 字节与 \n\n 边界处切开分块发送）
      let frame1 = """
      : keepalive

      event: message.new
      id: evt-101
      data: {"accountId":"acc-live","sessionId":"arch@chatroom","sessionType":"group","rawid":"S101","timestamp":1792560001,"sourceName":"张工","content":"@所有人 请确认灰度窗口"}


      """
      let frame1Bytes = Array(frame1.utf8)
      let splitIdx = frame1Bytes.count - 5
      sink.sendChunk(Data(frame1Bytes[..<splitIdx]))
      sink.sendChunk(Data(frame1Bytes[splitIdx...]))

      // 2. \r\n\r\n 空行分隔 + 多行 data 拼接事件（故意把 \r\n\r\n 拆成两个 chunk）
      let frame2PartA = "event: message.new\r\nid: evt-102\r\ndata: {\"accountId\":\"acc-live\",\"sessionId\":\"arch@chatroom\","
      let frame2PartB = "\r\ndata: \"sessionType\":\"group\",\"rawid\":\"S102\",\"timestamp\":1792560002,\"content\":\"第二条实时推送\"}\r"
      let frame2PartC = "\n\r\n"
      sink.sendChunk(frame2PartA)
      sink.sendChunk(frame2PartB)
      sink.sendChunk(frame2PartC)

      // 3. 缺省 event 名（默认应归一为 "message"）
      sink.sendChunk("data: {\"ping\":\"ok\"}\n\n")
    }

    let client = AlphaClient(token: token, session: CoreTestURLProtocol.makeSession())
    var received: [SSEEvent] = []

    do {
      try await client.stream(account: account) { event in
        received.append(event)
      }
      XCTFail("SSE 流正常关闭后应抛出重连提示以驱动上层重连循环")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("推送连接已关闭"))
    }

    XCTAssertEqual(received.map(\.event), ["connected", "message.new", "message.new", "message"])
    XCTAssertEqual(received[1].id, "evt-101")
    XCTAssertEqual(received[2].id, "evt-102")

    let msg1 = try XCTUnwrap(
      PushMessage.decode(Data(received[1].data.utf8), account: account, allowedGroups: ["arch@chatroom"])
    )
    XCTAssertEqual(msg1.id, "S101")
    XCTAssertEqual(msg1.sender, "张工")
    XCTAssertEqual(msg1.text, "@所有人 请确认灰度窗口")

    let normalizedFrame2JSON = received[2].data.replacingOccurrences(of: "\n", with: "")
    let msg2 = try XCTUnwrap(
      PushMessage.decode(Data(normalizedFrame2JSON.utf8), account: account, allowedGroups: ["arch@chatroom"])
    )
    XCTAssertEqual(msg2.id, "S102")
    XCTAssertEqual(msg2.text, "第二条实时推送")
  }

  func testAlphaClientStreamNon200FailsWithoutEmittingConnectedOrLeakingUpstreamBody() async {
    CoreTestURLProtocol.setDataResponder { _ in
      (503, Data("secret-upstream-sse-body".utf8))
    }
    let client = AlphaClient(token: "synthetic-token", session: CoreTestURLProtocol.makeSession())
    var events: [SSEEvent] = []
    do {
      try await client.stream(account: "acc-1") { events.append($0) }
      XCTFail("HTTP 503 应当抛出推送不可用错误")
    } catch {
      XCTAssertTrue(events.isEmpty)
      XCTAssertFalse(error.localizedDescription.contains("secret-upstream-sse-body"))
    }
  }

  func testSQLiteDatabaseCustomBusyTimeoutFailsFastUnderWriteContention() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("qundao-sqlite-timeout-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let dbURL = dir.appendingPathComponent("test.sqlite")

    let db = try SQLiteDatabase.openProtectedWAL(
      at: dbURL,
      busyTimeoutMS: 15,
      schema: "CREATE TABLE IF NOT EXISTS kv (k TEXT PRIMARY KEY, v TEXT NOT NULL);"
    )
    try db.transaction {
      try db.run("INSERT INTO kv(k, v) VALUES(?, ?)", [.text("k1"), .text("v1")])
    }

    var blocker: OpaquePointer?
    XCTAssertEqual(sqlite3_open(dbURL.path, &blocker), SQLITE_OK)
    sqlite3_busy_timeout(blocker, 0)
    XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)

    let started = Date()
    XCTAssertThrowsError(
      try db.transaction {
        try db.run("INSERT INTO kv(k, v) VALUES(?, ?)", [.text("k2"), .text("v2")])
      }
    )
    let elapsed = Date().timeIntervalSince(started)
    XCTAssertLessThan(elapsed, 0.5, "自定义 15ms busyTimeoutMS 必须在锁冲突时快速返回")

    sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil)
    sqlite3_close(blocker)

    try db.transaction {
      try db.run("INSERT INTO kv(k, v) VALUES(?, ?)", [.text("k2"), .text("v2")])
    }
    var values: [String] = []
    try db.run("SELECT v FROM kv ORDER BY k") { row in
      values.append(SQLiteDatabase.text(row, 0))
    }
    XCTAssertEqual(values, ["v1", "v2"])
  }
}
