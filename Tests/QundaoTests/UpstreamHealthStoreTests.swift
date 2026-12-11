import Foundation
import QundaoCore
import XCTest
@testable import Qundao

final class UpstreamHealthStoreTests: XCTestCase {
  override func tearDown() {
    StubURLProtocol.reset()
    super.tearDown()
  }

  @MainActor
  private func fixture() throws -> (AppStore, URL, URLSession) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("群岛上游健康-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    let session = URLSession(configuration: config)
    let store = AppStore(
      disk: DiskStore(directory: root.appendingPathComponent("state")),
      configFile: AppConfigFile(url: root.appendingPathComponent("config/config.toml")),
      log: EventLog(directory: root.appendingPathComponent("logs")),
      urlSession: session
    )
    return (store, root, session)
  }

  private func sampleMessage(
    id: String = "m1",
    account: String = "synthetic-account",
    group: String = "synthetic-group@chatroom"
  ) -> Message {
    Message(
      id: id,
      accountID: account,
      groupID: group,
      senderID: "synthetic-peer",
      sender: "合成同事",
      text: "请确认合成方案的发布时间",
      timestamp: 1_700_000_000_000
    )
  }

  private func validResponsesPayload(messageID: String) throws -> Data {
    let inner: [String: Any] = [
      "summary": "合成摘要：同事询问发布时间",
      "relevant": true,
      "relevanceReason": "命中合成关键词",
      "evidenceIDs": [messageID],
      "judgements": []
    ]
    let innerText = String(decoding: try JSONSerialization.data(withJSONObject: inner), as: UTF8.self)
    let root: [String: Any] = [
      "status": "completed",
      "output": [
        [
          "type": "message",
          "content": [
            ["type": "output_text", "text": innerText]
          ]
        ]
      ]
    ]
    return try JSONSerialization.data(withJSONObject: root)
  }

  // MARK: - 1. saveSummaryConnection & saveAlphaConnection

  @MainActor
  func testSaveSummaryConnectionPersistsWithoutNetworkRequestAndClearsOldIssue() throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    StubURLProtocol.handler = { req in
      XCTFail("保存摘要配置不得发出任何网络请求：\(req.url?.absoluteString ?? "")")
      throw URLError(.cancelled)
    }

    store.recordUpstreamIssue(.summary, shortStatus: "鉴权失败", reason: "旧密钥错误")
    store.models = [CatalogModel.fallback(id: "old-model")]

    let config = SummaryConfiguration(baseURL: "https://proxy.example.com/openai/v1", model: "gpt-4.1-mini", reasoning: "medium")
    try store.saveSummaryConnection(config, key: "synthetic-openai-key")

    XCTAssertTrue(StubURLProtocol.recordedRequests.isEmpty, "保存摘要配置不能产生网络请求")
    XCTAssertNil(store.upstreamHealth.summary, "保存新摘要配置后应自动清除旧异常")
    XCTAssertTrue(store.models.isEmpty, "Base URL 或 Key 变更时应清空已缓存目录")
    XCTAssertEqual(store.cpaKey, "synthetic-openai-key")
    XCTAssertEqual(store.preferences.cpaBaseURL, "https://proxy.example.com/openai/v1")
    XCTAssertEqual(store.preferences.model, "gpt-4.1-mini")
    XCTAssertEqual(store.preferences.reasoning, "medium")

    let saved = try store.configFile.load()
    XCTAssertEqual(saved.cpaKey, "synthetic-openai-key")
    XCTAssertEqual(saved.cpaBaseURL, "https://proxy.example.com/openai/v1")
    XCTAssertEqual(saved.model, "gpt-4.1-mini")
    XCTAssertEqual(saved.reasoning, "medium")
  }

  @MainActor
  func testSaveSummaryConnectionRejectsInvalidURLAndPreservesOldState() throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let initial = SummaryConfiguration(baseURL: "https://api.openai.com/v1", model: "gpt-5.4", reasoning: "")
    try store.saveSummaryConnection(initial, key: "synthetic-valid-key")
    store.recordUpstreamIssue(.summary, shortStatus: "连接异常", reason: "保留旧异常")

    let invalid = SummaryConfiguration(baseURL: "https://user:pass@evil.example.com/v1?x=1", model: "bad-model", reasoning: "high")
    XCTAssertThrowsError(try store.saveSummaryConnection(invalid, key: "synthetic-new-key"))

    XCTAssertEqual(store.cpaKey, "synthetic-valid-key")
    XCTAssertEqual(store.preferences.cpaBaseURL, "https://api.openai.com/v1")
    XCTAssertEqual(store.preferences.model, "gpt-5.4")
    XCTAssertEqual(store.preferences.reasoning, "")
    XCTAssertEqual(store.upstreamHealth.summary?.shortStatus, "连接异常")
    XCTAssertTrue(StubURLProtocol.recordedRequests.isEmpty)
  }

  @MainActor
  func testSaveAlphaConnectionDoesNotTouchSummaryConfiguration() throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let summaryConfig = SummaryConfiguration(baseURL: "https://custom.example.com/v1", model: "gpt-5.4", reasoning: "low")
    try store.saveSummaryConnection(summaryConfig, key: "synthetic-summary-key")
    store.snapshot.preferences.accountID = "synthetic-account"

    try store.saveAlphaConnection(token: "synthetic-alpha-token")

    XCTAssertEqual(store.alphaToken, "synthetic-alpha-token")
    XCTAssertEqual(store.cpaKey, "synthetic-summary-key")
    XCTAssertEqual(store.preferences.cpaBaseURL, "https://custom.example.com/v1")
    XCTAssertEqual(store.preferences.model, "gpt-5.4")
    XCTAssertEqual(store.preferences.reasoning, "low")
  }

  // MARK: - 2. summarizeSnapshot 不请求 /models，且被动感知成败

  @MainActor
  func testSummarizeSnapshotUsesManualModelWithoutFetchingCatalogAndClearsIssue() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let message = sampleMessage(id: "m100")
    store.snapshot.preferences.accountID = message.accountID
    store.snapshot.preferences.selectedGroups = [message.groupID]
    try store.saveSummaryConnection(
      SummaryConfiguration(baseURL: "https://gateway.example.com/openai/v1", model: "my-manual-model", reasoning: ""),
      key: "synthetic-key"
    )
    XCTAssertTrue(store.models.isEmpty)
    store.recordUpstreamIssue(.summary, shortStatus: "超时", reason: "上次超时")

    let payload = try validResponsesPayload(messageID: message.id)
    StubURLProtocol.handler = { req in
      let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      return (response, payload)
    }

    let snapshot = UnreadSnapshot(
      scope: ConversationScope(account: message.accountID, group: message.groupID),
      groupName: "合成测试群",
      messages: [message]
    )
    let result = try await store.summarizeSnapshot(snapshot)

    XCTAssertTrue(result.relevant)
    XCTAssertNil(store.upstreamHealth.summary, "摘要成功后应自动清除摘要异常")
    let paths = StubURLProtocol.recordedRequests.compactMap { $0.url?.path }
    XCTAssertEqual(paths, ["/openai/v1/responses"], "手填模型摘要时严禁自动请求 /models")
    XCTAssertFalse(paths.contains(where: { $0.hasSuffix("/models") }))
  }

  @MainActor
  func testSummarizeSnapshotFailureRecordsClassifiedIssueWithoutAdvancingMarker() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let message = sampleMessage(id: "m200")
    let scope = ConversationScope(account: message.accountID, group: message.groupID)
    store.snapshot.preferences.accountID = message.accountID
    store.snapshot.preferences.selectedGroups = [message.groupID]
    try store.saveSummaryConnection(
      SummaryConfiguration(baseURL: "https://api.openai.com/v1", model: "gpt-5.4", reasoning: ""),
      key: "synthetic-key"
    )

    StubURLProtocol.handler = { req in
      let response = HTTPURLResponse(url: req.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!
      return (response, Data("{}".utf8))
    }

    // 模拟协调器已有排队任务，校验失败后带出准确 retryAt 且不推进成功标记
    store.summaries.enqueue(scope, trigger: .immediate)
    let snapshot = UnreadSnapshot(scope: scope, groupName: "合成测试群", messages: [message])

    do {
      _ = try await store.summarizeSnapshot(snapshot)
      XCTFail("预期 429 失败抛出")
    } catch {
      XCTAssertEqual(store.upstreamHealth.summary?.shortStatus, "限流")
      XCTAssertNotNil(store.upstreamHealth.summary?.retryAt)
      XCTAssertNil(store.summaries.state.markers[scope.key], "失败不得推进成功标记")
    }

    // 401 -> 鉴权失败
    StubURLProtocol.handler = { req in
      let response = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
      return (response, Data("{}".utf8))
    }
    do {
      _ = try await store.summarizeSnapshot(snapshot)
      XCTFail("预期 401 失败抛出")
    } catch {
      XCTAssertEqual(store.upstreamHealth.summary?.shortStatus, "鉴权失败")
    }

    // 超时 -> 超时
    StubURLProtocol.handler = { _ in throw URLError(.timedOut) }
    do {
      _ = try await store.summarizeSnapshot(snapshot)
      XCTFail("预期超时失败抛出")
    } catch {
      XCTAssertEqual(store.upstreamHealth.summary?.shortStatus, "超时")
    }
  }

  @MainActor
  func testManualLoadCatalogPreservesManualModelAndRecordsFailurePassively() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    try store.saveSummaryConnection(
      SummaryConfiguration(baseURL: "https://proxy.example.com/v1", model: "custom-kept-model", reasoning: "high"),
      key: "synthetic-key"
    )
    store.recordUpstreamIssue(.summary, shortStatus: "连接异常", reason: "先前失败")

    let catalogJSON = Data(#"{"data":[{"id":"gpt-5.4"},{"id":"gpt-4.1"}]}"#.utf8)
    StubURLProtocol.handler = { req in
      let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      return (response, catalogJSON)
    }

    await store.loadCatalog()
    XCTAssertEqual(store.models.map(\.id), ["gpt-5.4", "gpt-4.1"])
    XCTAssertEqual(store.preferences.model, "custom-kept-model", "已有手填模型名不得被目录拉取强行覆盖")
    XCTAssertEqual(store.preferences.reasoning, "high", "标准目录未提供 reasoningLevels 时不得清空手选推理强度")
    XCTAssertNil(store.upstreamHealth.summary)
    XCTAssertEqual(StubURLProtocol.recordedRequests.last?.url?.absoluteString, "https://proxy.example.com/v1/models")

    // 手动拉取失败时被动记录摘要异常
    StubURLProtocol.handler = { req in
      let response = HTTPURLResponse(url: req.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!
      return (response, Data())
    }
    await store.loadCatalog()
    XCTAssertEqual(store.upstreamHealth.summary?.shortStatus, "鉴权失败")
  }

  // MARK: - 3. Alpha 主动探活、REST/SSE 汇总优先级、及严禁探活模型服务

  @MainActor
  func testProbeAlphaHandlesEmptyTokenFailureAndRecoveryWithoutTouchingModels() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    // 未配置 Alpha token -> 记录“未配置”，不发网络请求
    await store.probeAlpha()
    XCTAssertEqual(store.upstreamHealth.alpha?.shortStatus, "未配置")
    XCTAssertTrue(StubURLProtocol.recordedRequests.isEmpty)

    // 配置 Alpha token 后，探活 401 -> 鉴权失败
    try store.saveAlphaConnection(token: "synthetic-alpha")
    XCTAssertNil(store.upstreamHealth.alpha)

    StubURLProtocol.handler = { req in
      let response = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
      return (response, Data())
    }
    await store.probeAlpha()
    XCTAssertEqual(store.upstreamHealth.alpha?.shortStatus, "鉴权失败")
    XCTAssertFalse(store.upstreamHealth.probingAlpha)

    // Alpha 恢复 200 -> 清除异常
    let accountsJSON = Data(#"{"status":"ok","accounts":[{"id":"acc-1","display_name":"合成账号","subject_id":"self-1","usable":true}]}"#.utf8)
    StubURLProtocol.handler = { req in
      let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      return (response, accountsJSON)
    }
    await store.probeAlpha()
    XCTAssertNil(store.upstreamHealth.alpha)
    XCTAssertFalse(store.upstreamHealth.probingAlpha)

    // 确认所有请求都只发往本地 Alpha (127.0.0.1:9527)，从未触碰任何外部模型服务
    XCTAssertFalse(StubURLProtocol.recordedRequests.isEmpty)
    for req in StubURLProtocol.recordedRequests {
      XCTAssertEqual(req.url?.host, "127.0.0.1")
      XCTAssertEqual(req.url?.port, 9527)
    }
  }

  @MainActor
  func testAlphaRESTTakesPrecedenceOverSSEAndStopClearsSSEOnly() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    store.running = true
    store.setAlphaSSEFailureMessage("推送连接关闭")
    XCTAssertEqual(store.upstreamHealth.alpha?.shortStatus, "推送断开")

    // 同时出现 REST 故障时优先显示 REST 故障
    store.setAlphaRESTFailure(AppFailure.message("Alpha REST 请求失败（401）：/api/v1/sessions"))
    XCTAssertEqual(store.upstreamHealth.alpha?.shortStatus, "鉴权失败")

    // REST 恢复后，仍在监听且 SSE 未恢复时回落显示“推送断开”
    store.setAlphaRESTFailure(nil)
    XCTAssertEqual(store.upstreamHealth.alpha?.shortStatus, "推送断开")

    // 停止监听后清除 SSE 异常
    store.stop()
    XCTAssertNil(store.upstreamHealth.alpha)
  }

  @MainActor
  func testBackgroundAlphaProbeRecoversRESTFailureAndNeverProbesModels() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    store.alphaProbeIntervalNanoseconds = 30_000_000 // 30ms 用于测试快速验证
    store.alphaToken = "synthetic-alpha"
    store.cpaKey = "synthetic-cpa"
    store.jevKey = "synthetic-jev"
    store.snapshot.preferences.decisionMethod = "jev"
    store.syncUpstreamConfigState()

    let accountsJSON = Data(#"{"status":"ok","accounts":[{"id":"acc-1","display_name":"合成账号","subject_id":"self-1","usable":true}]}"#.utf8)
    StubURLProtocol.handler = { req in
      let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      return (response, accountsJSON)
    }

    store.setAlphaRESTFailure(URLError(.cannotConnectToHost))
    XCTAssertEqual(store.upstreamHealth.alpha?.shortStatus, "未连接")

    await waitUntil { store.upstreamHealth.alpha == nil }
    XCTAssertNil(store.upstreamHealth.alpha)

    // 核对发出的探活请求仅指向 Alpha，绝对不包含 CPA / OpenAI / Jev
    XCTAssertFalse(StubURLProtocol.recordedRequests.isEmpty)
    for req in StubURLProtocol.recordedRequests {
      XCTAssertEqual(req.url?.host, "127.0.0.1")
      XCTAssertEqual(req.url?.path, "/api/v1/accounts")
    }
  }

  // MARK: - 4. Decision (Jev) 被动状态流转 & 未启用时自动清除 & 严禁主动探活

  @MainActor
  func testDecisionHealthTransitionsPassivelyAndClearsWhenDisabled() async throws {
    let (store, root, _) = try fixture()
    var nextOutcome: Result<[JevDecision], Error> = .failure(
      AppFailure.message("Jev 请求失败（401）：请检查决策服务密钥和模型权限；本地识别继续工作")
    )
    var callCount = 0
    let monitor = JevMonitor(store: store, evaluate: { _, _, _, _, _ in
      callCount += 1
      return try nextOutcome.get()
    })
    store.jevMonitor = monitor
    defer {
      monitor.stop(); store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush()
      try? FileManager.default.removeItem(at: root)
    }

    let message = sampleMessage(id: "m300")
    let scope = ConversationScope(account: message.accountID, group: message.groupID)
    store.snapshot.preferences.accountID = message.accountID
    store.snapshot.preferences.selectedGroups = [message.groupID]
    store.snapshot.preferences.decisionMethod = "jev"
    store.jevKey = "synthetic-jev"
    store.syncUpstreamConfigState()
    XCTAssertTrue(store.upstreamHealth.decisionEnabled)

    // 无待判断批次时启动 JevMonitor，严禁主动发请求探活
    monitor.start()
    try await Task.sleep(nanoseconds: 250_000_000)
    XCTAssertEqual(callCount, 0, "无消息批次时 JevMonitor 不得主动发起探活请求")
    XCTAssertNil(store.upstreamHealth.decision)

    // 真实批次失败 -> 记录决策异常及 retryAt
    monitor.receive([message], scope: scope)
    await waitUntil { store.upstreamHealth.decision != nil }
    XCTAssertEqual(store.upstreamHealth.decision?.shortStatus, "鉴权失败")
    XCTAssertNotNil(store.upstreamHealth.decision?.retryAt)
    XCTAssertEqual(store.upstreamHealth.activeIssues.map(\.kind), [.decision])

    // 模拟下一次判断成功 -> 自动清除异常
    let okData = try JSONSerialization.data(withJSONObject: [
      "answers": [
        "related_0": ["type": "noul", "noul": 0.1],
        "response_0": ["type": "noul", "noul": 0.1]
      ]
    ])
    nextOutcome = .success(try JevClient.parse(okData, messages: [message]))
    if var batches = store.snapshot.decisionBatches, !batches.isEmpty {
      batches[0].retryAt = Date().addingTimeInterval(-1)
      store.snapshot.decisionBatches = batches
    }
    await waitUntil { store.upstreamHealth.decision == nil }
    XCTAssertNil(store.upstreamHealth.decision)

    // 切回 local 模式 -> decisionEnabled = false 且自动清除旧异常
    store.recordUpstreamIssue(.decision, shortStatus: "回退本地", reason: "模拟超时")
    XCTAssertNotNil(store.upstreamHealth.decision)
    store.update { $0.decisionMethod = "local" }
    XCTAssertFalse(store.upstreamHealth.decisionEnabled)
    XCTAssertNil(store.upstreamHealth.decision)
    XCTAssertFalse(store.upstreamHealth.hasIssue)
  }

  // MARK: - 5. reloadConfig & 幂等记录

  @MainActor
  func testReloadConfigClearsSummaryIssueAndSyncsDecisionEnabled() throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    var initial = AppConfig()
    initial.cpaKey = "old-key"
    initial.cpaBaseURL = "https://api.openai.com/v1"
    initial.model = "gpt-5.4"
    initial.decisionMethod = "jev"
    initial.jevKey = "jev-key"
    try store.configFile.save(initial)
    store.reloadConfig(initial: true)
    XCTAssertTrue(store.upstreamHealth.decisionEnabled)

    store.models = [CatalogModel.fallback(id: "gpt-5.4")]
    store.recordUpstreamIssue(.summary, shortStatus: "连接异常", reason: "旧错误")
    store.recordUpstreamIssue(.decision, shortStatus: "限流", reason: "旧限流")

    var updated = initial
    updated.cpaBaseURL = "https://new-proxy.example.com/v1"
    updated.decisionMethod = "local"
    try store.configFile.save(updated)
    store.reloadConfig(initial: false)

    XCTAssertNil(store.upstreamHealth.summary, "外部修改 cpa.base_url 后应自动清除摘要异常")
    XCTAssertTrue(store.models.isEmpty, "外部修改 cpa.base_url 后应失效旧目录")
    XCTAssertFalse(store.upstreamHealth.decisionEnabled)
    XCTAssertNil(store.upstreamHealth.decision, "切回 local 后应清除决策异常")
  }

  @MainActor
  func testRecordUpstreamIssuePreservesFirstOccurredAtAndSkipsDuplicateWrites() throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    store.recordUpstreamIssue(.summary, shortStatus: "连接异常", reason: "失败 A")
    let firstTimestamp = try XCTUnwrap(store.upstreamHealth.summary?.occurredAt)

    // 相同内容重复记录不改变 occurredAt
    store.recordUpstreamIssue(.summary, shortStatus: "连接异常", reason: "失败 A")
    XCTAssertEqual(store.upstreamHealth.summary?.occurredAt, firstTimestamp)

    // 连续同类报错保留首次 occurredAt
    store.recordUpstreamIssue(.summary, shortStatus: "超时", reason: "失败 B")
    XCTAssertEqual(store.upstreamHealth.summary?.shortStatus, "超时")
    XCTAssertEqual(store.upstreamHealth.summary?.occurredAt, firstTimestamp)

    // 清除后不会崩溃，且重复清除安全
    store.clearUpstreamIssue(.summary)
    XCTAssertNil(store.upstreamHealth.summary)
    store.clearUpstreamIssue(.summary)
    XCTAssertNil(store.upstreamHealth.summary)
  }

  // MARK: - 6. 回归测试：Issue-1 / Issue-2 / Issue-3 竞态与取消过滤

  @MainActor
  func testStopGroupStateRefreshDoesNotReviveAlphaProbeLoopWhenPreviousErrorExists() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    store.alphaProbeIntervalNanoseconds = 60_000_000_000 // 不在测试期间实际发第 2 次探活，只检查任务句柄
    store.alphaToken = "synthetic-alpha"
    store.snapshot.preferences.accountID = "acc-1"

    // 第一次刷新失败，产生 groupStatesError 与 alphaRESTFailure 并启动后台探活循环
    StubURLProtocol.handler = { req in
      let response = HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
      return (response, Data())
    }
    await store.refreshGroupStates()
    XCTAssertNotNil(store.groupStatesError)
    XCTAssertNotNil(store.upstreamHealth.alpha)
    XCTAssertTrue(store.isAlphaProbeLoopActive)

    // 停止群状态刷新时，groupStates.cancel() 会触发 changed(state) 且仍带旧 state.error，绝不得复活后台探活循环
    store.stopGroupStateRefresh()
    XCTAssertFalse(store.isAlphaProbeLoopActive, "stopGroupStateRefresh 后不得因旧 groupStatesError 复活后台探活循环")
  }

  @MainActor
  func testProbeAlphaRecoveryDoesNotFlashStaleGroupStatesErrorWhileRefreshing() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    store.alphaProbeIntervalNanoseconds = 60_000_000_000
    store.alphaToken = "synthetic-alpha"
    store.snapshot.preferences.accountID = "acc-1"

    // 先制造一次 groupStates 刷新失败，留下旧 state.error
    StubURLProtocol.handler = { req in
      let response = HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
      return (response, Data())
    }
    await store.refreshGroupStates()
    XCTAssertNotNil(store.groupStatesError)
    XCTAssertEqual(store.upstreamHealth.alpha?.shortStatus, "未连接")

    // 现在让 /api/v1/accounts 立即成功，而 /api/v1/sessions 挂起，观察期间 upstreamHealth.alpha 是否会回闪旧错
    let accountsJSON = Data(#"{"status":"ok","accounts":[{"id":"acc-1","display_name":"合成账号","subject_id":"self-1","usable":true}]}"#.utf8)
    let sessionsJSON = Data(#"{"status":"ok","account_id":"acc-1","items":[],"hasMore":false,"offset":0,"scanComplete":true}"#.utf8)
    let lock = NSLock()
    var pendingSessionFinish: (() -> Void)?
    var sessionsStarted = false
    StubURLProtocol.handler = nil
    StubURLProtocol.asyncHandler = { req, finish in
      if req.url?.path == "/api/v1/accounts" {
        let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        finish(.success((response, accountsJSON)))
      } else if req.url?.path == "/api/v1/sessions" {
        lock.withLock {
          sessionsStarted = true
          pendingSessionFinish = {
            let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            finish(.success((response, sessionsJSON)))
          }
        }
      } else {
        finish(.failure(URLError(.unsupportedURL)))
      }
    }

    let probeTask = Task { await store.probeAlpha() }
    await waitUntil { lock.withLock { sessionsStarted } }

    // 此时 loadGroupStates 正在 refreshing == true 且 GroupStateSynchronizer 仍带旧 error
    XCTAssertTrue(store.groupStatesRefreshing)
    XCTAssertNil(store.upstreamHealth.alpha, "探活清除异常后，sessions 刷新中不得因旧 state.error 回闪异常")

    // 放行 sessions 请求，探活正常结束
    let finish = lock.withLock { pendingSessionFinish }
    finish?()
    await probeTask.value
    XCTAssertNil(store.upstreamHealth.alpha)
    XCTAssertFalse(store.upstreamHealth.probingAlpha)
  }

  @MainActor
  func testCancelledOldAlphaProbeTaskDoesNotClearNewerProbeTaskHandle() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    store.alphaProbeIntervalNanoseconds = 10_000_000 // 10ms 触发一次探活
    store.alphaToken = "synthetic-alpha"
    store.snapshot.preferences.accountID = ""

    let lock = NSLock()
    var firstStarted = false
    var firstFinish: (() -> Void)?
    var requestIndex = 0
    StubURLProtocol.asyncHandler = { req, finish in
      let idx = lock.withLock { () -> Int in
        requestIndex += 1
        return requestIndex
      }
      if idx == 1 {
        lock.withLock {
          firstStarted = true
          firstFinish = {
            finish(.failure(URLError(.cancelled)))
          }
        }
      } else {
        // 保持第 2 个探活请求挂起，避免马上完成
        lock.withLock {
          _ = req
        }
      }
    }

    store.ensureAlphaProbeIfNeeded()
    await waitUntil { lock.withLock { firstStarted } }
    XCTAssertTrue(store.isAlphaProbeLoopActive)

    // 停掉旧任务 T1，立刻用较长间隔启动新任务 T2
    store.stopAlphaProbe()
    store.alphaProbeIntervalNanoseconds = 60_000_000_000
    store.ensureAlphaProbeIfNeeded()
    XCTAssertTrue(store.isAlphaProbeLoopActive)

    // 放行旧任务 T1 退出
    let finishOld = lock.withLock { firstFinish }
    finishOld?()
    try await Task.sleep(nanoseconds: 50_000_000)

    XCTAssertTrue(store.isAlphaProbeLoopActive, "已取消的旧探活任务退出时绝不能把新探活任务句柄清零")
    store.stopAlphaProbe()
    XCTAssertFalse(store.isAlphaProbeLoopActive)
  }

  @MainActor
  func testChangingAlphaTokenCancelsSlowManualProbeAndUnblocksNewProbe() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    try store.saveAlphaConnection(token: "old-token")
    let accountsJSON = Data(#"{"status":"ok","accounts":[{"id":"acc-new","display_name":"新账号","subject_id":"self-new","usable":true}]}"#.utf8)
    let lock = NSLock()
    var oldStarted = false
    var oldFinish: (() -> Void)?

    StubURLProtocol.asyncHandler = { req, finish in
      let auth = req.value(forHTTPHeaderField: "Authorization")
      if auth == "Bearer old-token" {
        lock.withLock {
          oldStarted = true
          oldFinish = { finish(.failure(URLError(.timedOut))) }
        }
      } else if auth == "Bearer new-token" {
        let response = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        finish(.success((response, accountsJSON)))
      } else {
        finish(.failure(URLError(.userAuthenticationRequired)))
      }
    }

    let oldProbe = Task { await store.probeAlpha() }
    await waitUntil { lock.withLock { oldStarted } }
    XCTAssertTrue(store.upstreamHealth.probingAlpha)

    // 慢请求阻塞期间切换新 token，应立刻取消旧探活并解除 probingAlpha 阻塞
    try store.saveAlphaConnection(token: "new-token")
    XCTAssertFalse(store.upstreamHealth.probingAlpha, "切换 Alpha token 后应解除旧探活的 probingAlpha 占用")

    // 新 token 探活立即成功，不受旧请求阻塞
    await store.probeAlpha()
    XCTAssertNil(store.upstreamHealth.alpha)
    XCTAssertEqual(store.accounts.first?.id, "acc-new")

    // 即使旧请求此时才迟到返回超时错误，也不能污染新 token 的健康状态
    let finishOld = lock.withLock { oldFinish }
    finishOld?()
    await oldProbe.value
    XCTAssertNil(store.upstreamHealth.alpha, "旧 token 探活的迟到超时错误不得污染新状态")
  }

  @MainActor
  func testStaleSSEStreamErrorAfterRestartStreamCannotOverwriteHealthyStream() throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    store.alphaToken = "synthetic-alpha"
    store.snapshot.preferences.accountID = "acc-1"
    store.running = true

    // 记录旧流的 generation 与 streamGeneration，并触发重启
    let gen = store.generation
    let oldStreamGen = store.streamGeneration
    store.restartStream()
    let newStreamGen = store.streamGeneration
    XCTAssertNotEqual(oldStreamGen, newStreamGen)

    func makeSSE(_ name: String) throws -> SSEEvent {
      var parser = SSEParser()
      _ = parser.consume("event: \(name)")
      _ = parser.consume("data: {}")
      return try XCTUnwrap(parser.consume(""))
    }

    // 新流连接成功
    store.streamEvent(try makeSSE("connected"), generation: gen, streamGeneration: newStreamGen)
    XCTAssertNil(store.upstreamHealth.alpha)

    // 旧流在取消生效前吐出迟到的 stream.error，必须被忽略
    store.streamEvent(try makeSSE("stream.error"), generation: gen, streamGeneration: oldStreamGen)
    XCTAssertNil(store.upstreamHealth.alpha, "旧 SSE 流的迟到 stream.error 不得覆盖新流健康状态")

    // 新流自身的 stream.error 则正常生效
    store.streamEvent(try makeSSE("stream.error"), generation: gen, streamGeneration: newStreamGen)
    XCTAssertEqual(store.upstreamHealth.alpha?.shortStatus, "推送断开")
  }

  @MainActor
  func testURLErrorCancelledIsIgnoredInCatalogAndAlphaFailureHandlers() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    try store.saveSummaryConnection(
      SummaryConfiguration(baseURL: "https://api.openai.com/v1", model: "gpt-5.4", reasoning: ""),
      key: "synthetic-key"
    )

    StubURLProtocol.handler = { _ in throw URLError(.cancelled) }
    await store.loadCatalog()
    XCTAssertNil(store.upstreamHealth.summary, "URLSession 抛出的 URLError(.cancelled) 不得误记为摘要异常")

    store.running = true
    store.setAlphaRESTFailure(URLError(.cancelled))
    store.setAlphaSSEFailure(URLError(.cancelled))
    XCTAssertNil(store.upstreamHealth.alpha, "URLError(.cancelled) 不得误记为 Alpha REST/SSE 异常")
  }

  @MainActor
  func testLegacyConfigWithoutBaseURLPreservesLegacyCPABaseURL() async throws {
    let (store, root, _) = try fixture()
    defer { store.stop(); store.stopGroupStateRefresh(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }
    let configURL = store.configFile.url
    try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    // 旧版 config.toml 含 CPA 密钥和模型，但不含 base_url
    let legacyTOML = """
    [alpha]
    token = "synthetic-alpha"

    [cpa]
    api_key = "synthetic-legacy-cpa-key"
    model = "gpt-6.1-sol"
    reasoning = "low"
    """
    try legacyTOML.write(to: configURL, atomically: true, encoding: .utf8)
    store.reloadConfig(initial: true)

    XCTAssertEqual(store.cpaKey, "synthetic-legacy-cpa-key")
    XCTAssertEqual(store.preferences.model, "gpt-6.1-sol")
    XCTAssertEqual(store.preferences.reasoning, "low")
    XCTAssertEqual(store.preferences.cpaBaseURL, SummaryConfiguration.legacyCPABaseURL)
    XCTAssertEqual(store.preferences.summaryConfiguration.baseURL, SummaryConfiguration.legacyCPABaseURL)

    // 全新配置（既无 api_key 又无 model 且无 base_url）依然默认标准 OpenAI 地址
    let freshTOML = """
    [alpha]
    token = "synthetic-alpha"

    [cpa]
    api_key = ""
    model = ""
    """
    try freshTOML.write(to: configURL, atomically: true, encoding: .utf8)
    store.reloadConfig(initial: false)
    XCTAssertNil(store.preferences.cpaBaseURL)
    XCTAssertEqual(store.preferences.summaryConfiguration.baseURL, SummaryConfiguration.defaultBaseURL)
  }

  @MainActor
  private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
    for _ in 0..<200 {
      if condition() { return }
      try? await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTFail("等待上游健康状态变化超时", file: file, line: line)
  }
}

private final class StubURLProtocol: URLProtocol {
  typealias AsyncHandler = (URLRequest, @escaping (Result<(HTTPURLResponse, Data), Error>) -> Void) -> Void
  private static let lock = NSLock()
  private static var _recordedRequests: [URLRequest] = []
  private static var _handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
  private static var _asyncHandler: AsyncHandler?
  private var finished = false
  private let instanceLock = NSLock()

  static var recordedRequests: [URLRequest] {
    lock.withLock { _recordedRequests }
  }

  static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))? {
    get { lock.withLock { _handler } }
    set { lock.withLock { _handler = newValue; if newValue != nil { _asyncHandler = nil } } }
  }

  static var asyncHandler: AsyncHandler? {
    get { lock.withLock { _asyncHandler } }
    set { lock.withLock { _asyncHandler = newValue; if newValue != nil { _handler = nil } } }
  }

  static func reset() {
    lock.withLock {
      _recordedRequests = []
      _handler = nil
      _asyncHandler = nil
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  private func complete(_ result: Result<(HTTPURLResponse, Data), Error>) {
    let shouldDeliver = instanceLock.withLock { () -> Bool in
      guard !finished else { return false }
      finished = true
      return true
    }
    guard shouldDeliver else { return }
    switch result {
    case .success(let (response, data)):
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    case .failure(let error):
      client?.urlProtocol(self, didFailWithError: error)
    }
  }

  override func startLoading() {
    let (syncHandler, asyncHandler) = Self.lock.withLock { () -> (((URLRequest) throws -> (HTTPURLResponse, Data))?, AsyncHandler?) in
      Self._recordedRequests.append(request)
      return (Self._handler, Self._asyncHandler)
    }
    if let asyncHandler {
      asyncHandler(request) { [weak self] result in
        self?.complete(result)
      }
      return
    }
    guard let syncHandler else {
      complete(.failure(URLError(.unsupportedURL)))
      return
    }
    do {
      complete(.success(try syncHandler(request)))
    } catch {
      complete(.failure(error))
    }
  }

  override func stopLoading() {
    instanceLock.withLock { finished = true }
  }
}
