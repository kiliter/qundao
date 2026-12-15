import XCTest
@testable import QundaoCore

final class JevTransportTests: XCTestCase {
  override func setUp() {
    super.setUp()
    CoreTestURLProtocol.reset()
  }
  override func tearDown() {
    CoreTestURLProtocol.reset()
    super.tearDown()
  }
  private func sample() -> Message {
    Message(id: "1", accountID: "test", groupID: "g", senderID: "other", sender: "测试同事",
            text: "请帮忙看一下发布", timestamp: 1)
  }
  private func client() -> JevClient {
    JevClient(key: "synthetic-test-key", session: CoreTestURLProtocol.makeSession())
  }
  func testOfficialTransportAndTypedDecision() async throws {
    CoreTestURLProtocol.setDataResponder { request in
      XCTAssertEqual(request.url?.absoluteString, "https://api.typesafe.ai/v1/systemone")
      XCTAssertEqual(request.httpMethod, "POST")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-test-key")
      return (200, Data(#"{"model":"jev-latest","answers":{"related_0":{"type":"noul","noul":0.9},"response_0":{"type":"noul","noul":0.8}}}"#.utf8))
    }
    let results = try await client().decide(messages: [sample()], context: [], names: ["测试用户"], keywords: [], selfID: "me")
    XCTAssertEqual(results.first?.needsResponse, 0.8)
  }
  func testServiceFailureProducesSafeFallbackError() async throws {
    CoreTestURLProtocol.setDataResponder { _ in (503, Data("不要向日志输出的服务正文".utf8)) }
    do {
      _ = try await client().decide(messages: [sample()], context: [], names: [], keywords: [], selfID: "me")
      XCTFail("服务失败不能返回成功决策")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("503"))
      XCTAssertTrue(error.localizedDescription.contains("本地识别继续工作"))
      XCTAssertFalse(error.localizedDescription.contains("不要向日志输出"))
    }
  }
  func testOpenRouterTransportAndDiagnosticsCaptureTypedIO() async throws {
    var records: [DiagnosticRecord] = []
    CoreTestURLProtocol.setDataResponder { request in
      XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/alpha/decisions")
      return (200, Data(#"{"answers":{"related_0":{"type":"noul","noul":0.9},"response_0":{"type":"noul","noul":0.8}}}"#.utf8))
    }
    let client = JevClient(key: "synthetic-key", configuration: .openRouter,
      session: CoreTestURLProtocol.makeSession(), trace: { records.append($0) })
    _ = try await client.decide(messages: [sample()], context: [], names: [], keywords: [], selfID: "me")
    XCTAssertEqual(records.map(\.event), ["请求开始", "决策完成"])
    XCTAssertEqual(records[0].correlationID, records[1].correlationID)
    XCTAssertTrue(records[0].input.contains("~typesafe/jev-latest"))
    XCTAssertTrue(records[0].input.contains("请帮忙看一下发布"))
    XCTAssertTrue(records[1].output.contains("0.9"))
    XCTAssertFalse(records[0].input.contains("synthetic-key"))
  }
  func testCPAInvalidOutputRetainsDiagnosticsAndDoesNotSucceed() async throws {
    var records: [DiagnosticRecord] = []
    CoreTestURLProtocol.setDataResponder { _ in (200, Data(#"{"status":"incomplete","echo":"synthetic-key"}"#.utf8)) }
    let model = try ModelCatalog.parse(Data(#"{"data":[{"id":"test-model"}]}"#.utf8))[0]
    let client = CPAClient(key: "synthetic-key", session: CoreTestURLProtocol.makeSession(), trace: { records.append($0) })
    do {
      _ = try await client.analyze(messages: [sample()], context: [], priorSummary: "", names: [], keywords: [], selfID: "me", model: model, reasoning: "")
      XCTFail("不完整输出不能成功")
    } catch {
      XCTAssertEqual(records.map(\.event), ["请求开始", "摘要失败"])
      XCTAssertTrue(records[1].output.contains("incomplete"))
      XCTAssertFalse(records[1].output.contains("synthetic-key"))
      XCTAssertTrue(records[1].error.contains("未完成"))
      XCTAssertEqual(records[1].statusCode, 200)
    }
  }

}
