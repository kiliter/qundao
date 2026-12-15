import XCTest
@testable import QundaoCore

final class SummaryResponsesTests: XCTestCase {
  override func setUp() {
    super.setUp()
    CoreTestURLProtocol.reset()
  }

  override func tearDown() {
    CoreTestURLProtocol.reset()
    super.tearDown()
  }

  private func session() -> URLSession {
    CoreTestURLProtocol.makeSession()
  }

  private func sampleMessage() -> Message {
    Message(id: "1", accountID: "a", groupID: "g", senderID: "other", sender: "同事", text: "请确认发布时间", timestamp: 100)
  }

  private func validResponse() throws -> Data {
    let result = AIResult(summary: "需要确认发布时间", relevant: true, relevanceReason: "涉及发布", evidenceIDs: ["1"], judgements: [])
    let text = String(decoding: try JSONEncoder().encode(result), as: UTF8.self)
    return try CoreTestHTTP.responsesEnvelopeData(outputText: text)
  }

  func testSummaryConfigurationEndpointNormalization() throws {
    XCTAssertEqual(SummaryConfiguration.openAI.baseURL, "https://api.openai.com/v1")
    XCTAssertEqual(SummaryConfiguration.openAI.model, "gpt-5.4")
    XCTAssertEqual(SummaryConfiguration.openAI.reasoning, "")

    let responsesCases: [(String, String)] = [
      ("https://api.openai.com", "https://api.openai.com/v1/responses"),
      ("https://api.openai.com/", "https://api.openai.com/v1/responses"),
      ("https://api.openai.com/v1", "https://api.openai.com/v1/responses"),
      ("https://api.openai.com/v1/", "https://api.openai.com/v1/responses"),
      ("https://api.openai.com/v1/responses", "https://api.openai.com/v1/responses"),
      ("https://api.openai.com/v1/responses/", "https://api.openai.com/v1/responses"),
      ("https://api.openai.com/v1/models", "https://api.openai.com/v1/responses"),
      ("https://api.openai.com/v1/models/", "https://api.openai.com/v1/responses"),
      ("https://proxy.example.com/openai/v1", "https://proxy.example.com/openai/v1/responses"),
      ("https://proxy.example.com/openai/v1/responses", "https://proxy.example.com/openai/v1/responses"),
      ("https://proxy.example.com/openai/v1/models", "https://proxy.example.com/openai/v1/responses"),
      ("https://proxy.example.com/models", "https://proxy.example.com/responses"),
      ("https://proxy.example.com/my-models", "https://proxy.example.com/my-models/responses"),
      ("http://127.0.0.1:8080/v1", "http://127.0.0.1:8080/v1/responses"),
    ]
    for (input, expected) in responsesCases {
      let config = SummaryConfiguration(baseURL: input, model: "gpt-5.4", reasoning: "")
      XCTAssertEqual(try config.responsesEndpoint().absoluteString, expected, input)
    }

    let modelsCases: [(String, String)] = [
      ("https://api.openai.com", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/v1", "https://api.openai.com/v1/models"),
      ("https://api.openai.com/v1/responses", "https://api.openai.com/v1/models"),
      ("https://proxy.example.com/openai/v1/", "https://proxy.example.com/openai/v1/models"),
      ("https://proxy.example.com/openai/v1/responses/", "https://proxy.example.com/openai/v1/models"),
      ("https://proxy.example.com/openai/v1/models", "https://proxy.example.com/openai/v1/models"),
    ]
    for (input, expected) in modelsCases {
      let config = SummaryConfiguration(baseURL: input, model: "", reasoning: "")
      XCTAssertEqual(try config.modelsEndpoint().absoluteString, expected, input)
    }
  }

  func testSummaryConfigurationRejectsUnsafeURLs() {
    let invalid = [
      "",
      "   ",
      "api.openai.com/v1",
      "ftp://api.openai.com/v1",
      "https://user:pass@api.openai.com/v1",
      "https://user@api.openai.com/v1",
      "https://api.openai.com/v1?api_key=secret",
      "https://api.openai.com/v1#section",
      "https://bad host/v1",
    ]
    for input in invalid {
      let config = SummaryConfiguration(baseURL: input, model: "gpt-5.4", reasoning: "")
      XCTAssertThrowsError(try config.responsesEndpoint(), input)
      XCTAssertThrowsError(try config.modelsEndpoint(), input)
    }
  }

  func testCatalogModelFallbackBudget() {
    let model = CatalogModel.fallback(id: " gpt-5.4 ")
    XCTAssertEqual(model.id, "gpt-5.4")
    XCTAssertEqual(model.name, "gpt-5.4")
    XCTAssertNil(model.context)
    XCTAssertNil(model.outputLimit)
    XCTAssertEqual(model.effectivePercent, 95)
    XCTAssertTrue(model.reasoningLevels.isEmpty)
    XCTAssertNil(model.defaultReasoning)
    XCTAssertFalse(model.native)
    XCTAssertEqual(model.inputBudget, 9468)
  }

  func testStandardOpenAIModelsCatalogParsing() throws {
    let payload = #"{"object":"list","data":[{"id":"gpt-5.4","object":"model"},{"id":"gpt-4.1-mini","object":"model"},{"id":"gpt-5.4"}]}"#
    let models = try ModelCatalog.parse(Data(payload.utf8))
    XCTAssertEqual(models.map(\.id), ["gpt-5.4", "gpt-4.1-mini"])
    XCTAssertTrue(models.allSatisfy { !$0.native && $0.context == nil && $0.reasoningLevels.isEmpty })
  }

  func testClientCatalogUsesCustomBaseURLAndStandardHeaders() async throws {
    CoreTestURLProtocol.setDataResponder { request in
      XCTAssertEqual(request.url?.absoluteString, "https://proxy.example.com/openai/v1/models")
      XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-synthetic")
      XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "qundao/0.5")
      XCTAssertNil(request.url?.query)
      return (200, Data(#"{"data":[{"id":"gpt-5.4"}]}"#.utf8))
    }
    let client = CPAClient(key: "sk-synthetic", baseURL: "https://proxy.example.com/openai/v1/responses", session: session())
    let models = try await client.catalog()
    XCTAssertEqual(models.map(\.id), ["gpt-5.4"])
  }

  func testClientSummarizeCustomBaseURLAndReasoningHandling() async throws {
    let fallbackModel = CatalogModel.fallback(id: "gpt-5.4")
    let client = CPAClient(key: "sk-synthetic", baseURL: "https://proxy.example.com/openai/v1", session: session())

    // 1. reasoning 为空字符串时请求体不含 reasoning 字段
    CoreTestURLProtocol.setDataResponder { request in
      XCTAssertEqual(request.url?.absoluteString, "https://proxy.example.com/openai/v1/responses")
      let body = try CoreTestHTTP.readJSONObject(request)
      XCTAssertEqual(body["model"] as? String, "gpt-5.4")
      XCTAssertNil(body["reasoning"])
      return (200, try self.validResponse())
    }
    _ = try await client.analyze(
      messages: [sampleMessage()], context: [], priorSummary: "", names: [], keywords: [],
      selfID: "me", model: fallbackModel, reasoning: ""
    )

    // 2. 手动填写模型（reasoningLevels 为空）且用户指定 reasoning 时直接传递 effort
    CoreTestURLProtocol.setDataResponder { request in
      let body = try CoreTestHTTP.readJSONObject(request)
      let reasoning = try XCTUnwrap(body["reasoning"] as? [String: String])
      XCTAssertEqual(reasoning["effort"], "medium")
      return (200, try self.validResponse())
    }
    _ = try await client.analyze(
      messages: [sampleMessage()], context: [], priorSummary: "", names: [], keywords: [],
      selfID: "me", model: fallbackModel, reasoning: " medium "
    )

    // 3. 目录列出了 reasoningLevels 时仅传递受支持的等级
    let catalogModel = try ModelCatalog.parse(Data(#"{"models":[{"slug":"o-test","supported_reasoning_levels":[{"effort":"low"}]}]}"#.utf8))[0]
    CoreTestURLProtocol.setDataResponder { request in
      let body = try CoreTestHTTP.readJSONObject(request)
      XCTAssertNil(body["reasoning"])
      return (200, try self.validResponse())
    }
    _ = try await client.analyze(
      messages: [sampleMessage()], context: [], priorSummary: "", names: [], keywords: [],
      selfID: "me", model: catalogModel, reasoning: "high"
    )
  }

  func testClientHTTPErrorUsesNewMessageWithoutLeakingBody() async {
    CoreTestURLProtocol.setDataResponder { _ in (401, Data("secret-upstream-response-body".utf8)) }
    let client = CPAClient(key: "sk-synthetic", baseURL: "https://proxy.example.com/v1", session: session())
    do {
      _ = try await client.catalog()
      XCTFail("401 应抛出错误")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("摘要模型请求失败（401）"))
      XCTAssertFalse(error.localizedDescription.contains("secret-upstream-response-body"))
    }
  }

  func testPreferencesSummaryConfigurationAndLegacySnapshotCompatibility() throws {
    var prefs = Preferences()
    XCTAssertEqual(prefs.summaryConfiguration.baseURL, SummaryConfiguration.defaultBaseURL)
    XCTAssertEqual(prefs.summaryConfiguration.reasoning, "")

    prefs.cpaBaseURL = "https://proxy.example.com/openai/v1"
    prefs.model = "gpt-5.4"
    prefs.reasoning = "low"
    XCTAssertEqual(prefs.summaryConfiguration, SummaryConfiguration(baseURL: "https://proxy.example.com/openai/v1", model: "gpt-5.4", reasoning: "low"))

    // 模拟旧快照缺少 cpaBaseURL 字段
    var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(prefs)) as? [String: Any])
    object.removeValue(forKey: "cpaBaseURL")
    let decoded = try JSONDecoder().decode(Preferences.self, from: JSONSerialization.data(withJSONObject: object))
    XCTAssertNil(decoded.cpaBaseURL)
    XCTAssertEqual(decoded.summaryConfiguration.baseURL, SummaryConfiguration.defaultBaseURL)
    XCTAssertEqual(decoded.reasoning, "low")
  }
}
