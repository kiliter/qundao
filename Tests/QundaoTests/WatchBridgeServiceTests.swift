import XCTest
@testable import Qundao
import QundaoCore

final class WatchBridgeServiceTests: XCTestCase {
  @MainActor
  private func fixture(corruptDatabase: Bool = false) throws -> (AppStore, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("群岛手表桥接-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let suiteName = "cn.kiliter.qundao.tests.watchbridge.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    addTeardownBlock {
      defaults.removePersistentDomain(forName: suiteName)
    }
    let stateDir = root.appendingPathComponent("state", isDirectory: true)
    if corruptDatabase {
      try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
      let dbURL = stateDir.appendingPathComponent(SnapshotPersistence.databaseName)
      try Data("corrupted-not-a-sqlite-database".utf8).write(to: dbURL)
    }
    let remindersBackend = TestMockRemindersBackend.withDefaultMailCalendar()
    let remindersStore = RemindersStore(backend: remindersBackend, defaults: defaults)
    let store = AppStore(
      disk: DiskStore(directory: stateDir),
      configFile: AppConfigFile(url: root.appendingPathComponent("config/config.toml")),
      log: EventLog(directory: root.appendingPathComponent("logs")),
      urlSession: AppTestURLProtocol.makeSession(),
      remindersStore: remindersStore,
      mailSource: TestMockMailSource(isRunning: false),
      userDefaults: defaults
    )
    return (store, root)
  }

  private func decodePayload(at url: URL) throws -> WatchBridgeService.ExportPayload {
    let data = try Data(contentsOf: url)
    return try JSONDecoder().decode(WatchBridgeService.ExportPayload.self, from: data)
  }

  private func posixPermissions(at url: URL) throws -> Int {
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    return try XCTUnwrap((attrs[.posixPermissions] as? NSNumber)?.intValue)
  }

  private func fileInode(at url: URL) throws -> UInt64 {
    let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
    return try XCTUnwrap((attrs[.systemFileNumber] as? NSNumber)?.uint64Value)
  }

  private func readOrdinaryEventLogs(in logDirectory: URL) throws -> String {
    let files = try FileManager.default.contentsOfDirectory(at: logDirectory, includingPropertiesForKeys: nil)
      .filter { $0.pathExtension == "jsonl" }
    return try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
  }

  @MainActor
  func testExportIncludesOnlyRelatedPendingEntriesWithStrictPermissions() throws {
    let (store, root) = try fixture()
    defer { store.stop(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let account = "synthetic-account"
    store.snapshot.preferences.accountID = account

    let msgRelated = Message(
      id: "m-rel", accountID: account, groupID: "g1@chatroom",
      senderID: "u1", sender: "合成同事A", text: "合成测试：请确认发布时间", timestamp: 1_700_000_000_000
    )
    let msgUnrelated = Message(
      id: "m-unrel", accountID: account, groupID: "g2@chatroom",
      senderID: "u2", sender: "合成同事B", text: "合成测试：普通闲聊摘要", timestamp: 1_700_000_001_000
    )
    let msgDirect = Message(
      id: "m-dir", accountID: account, groupID: "g3@chatroom",
      senderID: "u3", sender: "合成同事C", text: "@你 合成测试直接提及", timestamp: 1_700_000_002_000
    )
    let msgRead = Message(
      id: "m-read", accountID: account, groupID: "g4@chatroom",
      senderID: "u4", sender: "合成同事D", text: "合成测试：已读摘要消息", timestamp: 1_700_000_003_000
    )
    let msgSuperseded = Message(
      id: "m-old", accountID: account, groupID: "g1@chatroom",
      senderID: "u1", sender: "合成同事A", text: "合成测试：被覆盖旧摘要消息", timestamp: 1_699_999_990_000
    )
    let msgDone = Message(
      id: "m-done", accountID: account, groupID: "g5@chatroom",
      senderID: "u5", sender: "合成同事E", text: "合成测试：已完成提醒", timestamp: 1_700_000_004_000
    )
    let msgSnoozed = Message(
      id: "m-snooze", accountID: account, groupID: "g6@chatroom",
      senderID: "u6", sender: "合成同事F", text: "合成测试：稍后提醒", timestamp: 1_700_000_005_000
    )

    let relatedDigest = Digest(
      accountID: account, groupID: "g1@chatroom", groupName: "合成相关群",
      text: "合成相关摘要内容", count: 1, evidence: [msgRelated],
      related: true, relevanceReason: "涉及你的发布排期"
    )
    let unrelatedDigest = Digest(
      accountID: account, groupID: "g2@chatroom", groupName: "合成普通闲聊群",
      text: "合成无关群聊摘要", count: 1, evidence: [msgUnrelated],
      related: false, relevanceReason: "与你无关"
    )
    var readDigest = Digest(
      accountID: account, groupID: "g4@chatroom", groupName: "合成已读群",
      text: "合成已读摘要", count: 1, evidence: [msgRead],
      related: true, relevanceReason: "涉及你的事项"
    )
    readDigest.attentionReadAt = Date()
    var supersededDigest = Digest(
      accountID: account, groupID: "g1@chatroom", groupName: "合成相关群",
      text: "合成旧版摘要", count: 1, evidence: [msgSuperseded],
      related: true, relevanceReason: "旧版"
    )
    supersededDigest.supersededBy = relatedDigest.id

    let directAttention = Attention(
      message: msgDirect, groupName: "合成直呼群", title: "合成同事C 找你",
      reason: "@你 提及", definite: true
    )
    var doneAttention = Attention(
      message: msgDone, groupName: "合成完成群", title: "已完成提醒",
      reason: "@你 提及", definite: true
    )
    doneAttention.status = "done"
    var snoozedAttention = Attention(
      message: msgSnoozed, groupName: "合成稍后群", title: "稍后提醒",
      reason: "@你 提及", definite: true
    )
    snoozedAttention.status = "snoozed"
    snoozedAttention.remindAt = Date().addingTimeInterval(900)

    store.snapshot.digests = [relatedDigest, unrelatedDigest, readDigest, supersededDigest]
    store.snapshot.attentions = [directAttention, doneAttention, snoozedAttention]

    let bridge = WatchBridgeService(store: store)
    bridge.start()
    defer { bridge.stop() }
    bridge.flush()

    let fileURL = store.disk.directory.appendingPathComponent(WatchBridgeService.fileName)
    XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    XCTAssertEqual(try posixPermissions(at: store.disk.directory), 0o700)
    XCTAssertEqual(try posixPermissions(at: fileURL), 0o600)

    let exported = try decodePayload(at: fileURL)
    XCTAssertGreaterThan(exported.exportedAt, 0)
    XCTAssertEqual(exported.count, 2)
    XCTAssertEqual(exported.items.count, 2)
    XCTAssertFalse(exported.items.contains(where: { $0.group == "合成普通闲聊群" }))
    XCTAssertFalse(exported.items.contains(where: { $0.group == "合成已读群" }))
    XCTAssertFalse(exported.items.contains(where: { $0.id == "summary|\(supersededDigest.id.uuidString)" }))
    XCTAssertFalse(exported.items.contains(where: { $0.id == "response|\(doneAttention.id)" }))
    XCTAssertFalse(exported.items.contains(where: { $0.id == "response|\(snoozedAttention.id)" }))
    XCTAssertTrue(exported.items.contains(where: { $0.id == "summary|\(relatedDigest.id.uuidString)" && $0.tag == "与你相关" }))
    XCTAssertTrue(exported.items.contains(where: { $0.id == "response|\(directAttention.id)" && $0.tag == "@你" && $0.urgent }))

    // 对已被覆盖旧摘要调用 handleMarkRead 不得误标覆盖它的新摘要
    bridge.handleMarkRead(entryID: "summary|\(supersededDigest.id.uuidString)")
    bridge.flush()
    XCTAssertEqual(store.pendingFocusCount, 2)
    XCTAssertNil(store.snapshot.digests.first(where: { $0.id == relatedDigest.id })?.attentionReadAt)

    // 通过手表桥接标记直接提醒已阅并验证群岛状态与导出文件同步
    bridge.handleMarkRead(entryID: "response|\(directAttention.id)")
    bridge.flush()
    XCTAssertEqual(store.pendingFocusCount, 1)

    let afterExported = try decodePayload(at: fileURL)
    XCTAssertEqual(afterExported.count, 1)
    XCTAssertEqual(afterExported.items.count, 1)
    XCTAssertEqual(afterExported.items.first?.id, "summary|\(relatedDigest.id.uuidString)")
  }

  @MainActor
  func testMergedTagSummaryPrioritizesEvidenceAndMarkReadPreservesSnoozedAndWeChatUnread() throws {
    let (store, root) = try fixture()
    defer { store.stop(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let account = "synthetic-merged"
    let groupID = "g-merged@chatroom"
    store.snapshot.preferences.accountID = account
    store.snapshot.groups = [ChatGroup(id: groupID, name: "合成合并群", unread: 9)]

    let messages = (1...6).map { idx in
      Message(
        id: "m\(idx)", accountID: account, groupID: groupID,
        senderID: "u\(idx)", sender: "合成成员\(idx)",
        text: idx == 1 ? "@你 请看最早这条关键消息" : "合成上下文消息 \(idx)",
        timestamp: 1_700_000_000_000 + Int64(idx * 1000)
      )
    }

    let digest = Digest(
      accountID: account, groupID: groupID, groupName: "合成合并群",
      text: "合成合并摘要", count: messages.count, evidence: messages,
      related: true, relevanceReason: "与你有关"
    )
    let pendingMention = Attention(
      message: messages[0], groupName: "合成合并群", title: "合成成员1 找你",
      reason: "消息结构中明确 @ 你", definite: true
    )
    var snoozed = Attention(
      message: messages[1], groupName: "合成合并群", title: "合成成员2 稍后处理",
      reason: "直接点名称呼", definite: true
    )
    snoozed.status = "snoozed"
    let snoozeUntil = Date().addingTimeInterval(900)
    snoozed.remindAt = snoozeUntil

    store.snapshot.digests = [digest]
    store.snapshot.attentions = [pendingMention, snoozed]

    let bridge = WatchBridgeService(store: store)
    bridge.start()
    defer { bridge.stop() }
    bridge.flush()

    let fileURL = store.disk.directory.appendingPathComponent(WatchBridgeService.fileName)
    let exported = try decodePayload(at: fileURL)
    XCTAssertEqual(exported.count, 1)
    let item = try XCTUnwrap(exported.items.first)
    XCTAssertEqual(item.id, "summary|\(digest.id.uuidString)")
    XCTAssertEqual(item.tag, "@你")
    XCTAssertTrue(item.urgent)
    // 最多 4 条证据，优先保留被 @ 命中的最早消息 m1，并按时间戳升序排列
    XCTAssertEqual(item.evidence.count, 4)
    XCTAssertEqual(item.evidence.first?.text, "@你 请看最早这条关键消息")
    XCTAssertEqual(item.evidence.map(\.ts), item.evidence.map(\.ts).sorted())
    XCTAssertEqual(item.evidence.last?.text, "合成上下文消息 6")

    bridge.handleMarkRead(entryID: item.id)
    bridge.flush()

    XCTAssertEqual(store.pendingFocusCount, 0)
    XCTAssertNotNil(store.snapshot.digests.first(where: { $0.id == digest.id })?.attentionReadAt)
    XCTAssertEqual(store.snapshot.attentions.first(where: { $0.id == pendingMention.id })?.status, "done")
    // 稍后提醒与微信未读计数绝不被改写
    let persistedSnoozed = try XCTUnwrap(store.snapshot.attentions.first(where: { $0.id == snoozed.id }))
    XCTAssertEqual(persistedSnoozed.status, "snoozed")
    XCTAssertNotNil(persistedSnoozed.remindAt)
    XCTAssertEqual(store.snapshot.groups.first(where: { $0.id == groupID })?.unread, 9)

    let after = try decodePayload(at: fileURL)
    XCTAssertEqual(after.count, 0)
    XCTAssertTrue(after.items.isEmpty)
  }

  @MainActor
  func testMarkReadMergedResponseMarksOnlyAttentionAndPreservesNewSummary() throws {
    let (store, root) = try fixture()
    defer { store.stop(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let account = "synthetic-race"
    let groupID = "g-race@chatroom"
    store.snapshot.preferences.accountID = account

    let m1 = Message(
      id: "m1", accountID: account, groupID: groupID,
      senderID: "u1", sender: "合成同事A", text: "@你 紧急确认", timestamp: 1_700_000_100_000
    )
    let m2 = Message(
      id: "m2", accountID: account, groupID: groupID,
      senderID: "u2", sender: "合成同事B", text: "补充了新排期信息", timestamp: 1_700_000_120_000
    )
    let attention = Attention(
      message: m1, groupName: "合成竞态群", title: "合成同事A 找你",
      reason: "消息结构中明确 @ 你", definite: true
    )

    store.snapshot.attentions = [attention]
    let bridge = WatchBridgeService(store: store)
    bridge.start()
    defer { bridge.stop() }
    bridge.flush()

    let fileURL = store.disk.directory.appendingPathComponent(WatchBridgeService.fileName)
    let before = try decodePayload(at: fileURL)
    XCTAssertEqual(before.items.first?.id, "response|\(attention.id)")

    // 手表尚未点已读时，群岛新生成包含 m1 + m2 的相关摘要，把独立提醒吸收进标签
    let newDigest = Digest(
      accountID: account, groupID: groupID, groupName: "合成竞态群",
      text: "合成新摘要含新增消息", count: 2, evidence: [m1, m2],
      related: true, relevanceReason: "涉及你的排期"
    )
    store.snapshot.digests = [newDigest]
    XCTAssertEqual(store.pendingAttention.entries.map(\.id), ["summary|\(newDigest.id.uuidString)"])

    // 此时手表发来旧的 response|<id> 已读指令：应仅标该提醒 done，绝不误标新摘要
    bridge.handleMarkRead(entryID: "response|\(attention.id)")
    bridge.flush()

    XCTAssertEqual(store.snapshot.attentions.first(where: { $0.id == attention.id })?.status, "done")
    XCTAssertNil(store.snapshot.digests.first(where: { $0.id == newDigest.id })?.attentionReadAt)
    XCTAssertEqual(store.pendingFocusCount, 1)

    let after = try decodePayload(at: fileURL)
    XCTAssertEqual(after.count, 1)
    let remaining = try XCTUnwrap(after.items.first)
    XCTAssertEqual(remaining.id, "summary|\(newDigest.id.uuidString)")
    XCTAssertFalse(remaining.urgent)
    XCTAssertEqual(remaining.tag, "与你相关")
  }

  @MainActor
  func testTagPrecisionAndEmptyAccountShortCircuit() throws {
    let (store, root) = try fixture()
    defer { store.stop(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let account = "synthetic-tags"
    let mAI = Message(
      id: "m-ai", accountID: account, groupID: "g1@chatroom",
      senderID: "u1", sender: "合成同事A", text: "第一行\r\n第二行\n第三行", timestamp: 1_700_000_200_000
    )
    let mFullWidthAt = Message(
      id: "m-at", accountID: account, groupID: "g2@chatroom",
      senderID: "u2", sender: "合成同事B", text: "＠小张 请看下", timestamp: 1_700_000_201_000
    )
    let mDirectName = Message(
      id: "m-name", accountID: account, groupID: "g3@chatroom",
      senderID: "u3", sender: "合成同事C", text: "小张帮忙确认下", timestamp: 1_700_000_202_000
    )

    let aiNonDefinite = Attention(
      message: mAI, groupName: "合成AI群", title: "可能需要你回应",
      reason: "AI 判断：提及项目排期并含 @ 讨论", definite: false
    )
    let fullWidthAt = Attention(
      message: mFullWidthAt, groupName: "合成全角群", title: "合成同事B 找你",
      reason: "文字明确 ＠小张", definite: true
    )
    let directName = Attention(
      message: mDirectName, groupName: "合成直呼群", title: "合成同事C 找你",
      reason: "直接点名称呼并提出请求：小张", definite: true
    )

    store.snapshot.attentions = [aiNonDefinite, fullWidthAt, directName]
    let bridge = WatchBridgeService(store: store)

    // accountID 为空时直接短路返回空负载
    store.snapshot.preferences.accountID = ""
    let emptyPayload = bridge.buildPayload()
    XCTAssertEqual(emptyPayload.accountID, "")
    XCTAssertEqual(emptyPayload.count, 0)
    XCTAssertTrue(emptyPayload.items.isEmpty)

    // 切到有效账号验证标签精度与换行清洗
    store.snapshot.preferences.accountID = account
    let payload = bridge.buildPayload()
    XCTAssertEqual(payload.count, 3)

    let itemAI = try XCTUnwrap(payload.items.first(where: { $0.id == "response|\(aiNonDefinite.id)" }))
    XCTAssertEqual(itemAI.tag, "需回应")
    XCTAssertEqual(itemAI.evidence.first?.text, "第一行 第二行 第三行")

    let itemAt = try XCTUnwrap(payload.items.first(where: { $0.id == "response|\(fullWidthAt.id)" }))
    XCTAssertEqual(itemAt.tag, "@你")

    let itemDirect = try XCTUnwrap(payload.items.first(where: { $0.id == "response|\(directName.id)" }))
    XCTAssertEqual(itemDirect.tag, "直接找你")

    // 非确定 AI 提醒并入摘要后同样归类为「需回应」，绝不误标「@你」
    let summaryWithAI = Digest(
      accountID: account, groupID: "g1@chatroom", groupName: "合成AI群",
      text: "合成AI摘要", count: 1, evidence: [mAI],
      related: true, relevanceReason: "AI 相关"
    )
    store.snapshot.digests = [summaryWithAI]
    let mergedPayload = bridge.buildPayload()
    let summaryItem = try XCTUnwrap(mergedPayload.items.first(where: { $0.id == "summary|\(summaryWithAI.id.uuidString)" }))
    XCTAssertEqual(summaryItem.tag, "需回应")
    XCTAssertTrue(summaryItem.urgent)
  }

  @MainActor
  func testAccountSwitchIsolationAndCrossAccountMarkReadIgnored() throws {
    let (store, root) = try fixture()
    defer { store.stop(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let accA = "synthetic-acc-A"
    let accB = "synthetic-acc-B"
    let mA1 = Message(id: "a1", accountID: accA, groupID: "ga1@chatroom", senderID: "u1", sender: "同事A", text: "A 群消息", timestamp: 1_700_000_300_000)
    let mA2 = Message(id: "a2", accountID: accA, groupID: "ga2@chatroom", senderID: "u2", sender: "同事A2", text: "@你 A 提醒", timestamp: 1_700_000_301_000)
    let mB1 = Message(id: "b1", accountID: accB, groupID: "gb1@chatroom", senderID: "u3", sender: "同事B", text: "B 群消息", timestamp: 1_700_000_302_000)

    let digestA = Digest(accountID: accA, groupID: "ga1@chatroom", groupName: "账号A群", text: "A摘要", count: 1, evidence: [mA1], related: true, relevanceReason: "A相关")
    let attA = Attention(message: mA2, groupName: "账号A直呼群", title: "A找你", reason: "@你", definite: true)
    let digestB = Digest(accountID: accB, groupID: "gb1@chatroom", groupName: "账号B群", text: "B摘要", count: 1, evidence: [mB1], related: true, relevanceReason: "B相关")

    store.snapshot.preferences.accountID = accA
    store.snapshot.digests = [digestA, digestB]
    store.snapshot.attentions = [attA]

    let bridge = WatchBridgeService(store: store)
    bridge.start()
    defer { bridge.stop() }
    bridge.flush()

    let fileURL = store.disk.directory.appendingPathComponent(WatchBridgeService.fileName)
    let payloadA = try decodePayload(at: fileURL)
    XCTAssertEqual(payloadA.accountID, accA)
    XCTAssertEqual(payloadA.count, 2)
    XCTAssertFalse(payloadA.items.contains(where: { $0.group == "账号B群" }))

    // 切换账号应自动触发重导出
    store.snapshot.preferences.accountID = accB
    let deadline = Date().addingTimeInterval(2.0)
    var payloadB = try decodePayload(at: fileURL)
    while payloadB.accountID != accB && Date() < deadline {
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
      bridge.flush()
      payloadB = try decodePayload(at: fileURL)
    }
    XCTAssertEqual(payloadB.accountID, accB)
    XCTAssertEqual(payloadB.count, 1)
    XCTAssertEqual(payloadB.items.first?.id, "summary|\(digestB.id.uuidString)")

    // 切账号后收到旧账号 entryID 或错配 accountID 必须安全忽略，不影响账号 A 或 B
    bridge.handleMarkRead(entryID: "response|\(attA.id)")
    bridge.handleMarkRead(entryID: "summary|\(digestA.id.uuidString)")
    bridge.handleMarkRead(entryID: "summary|\(digestB.id.uuidString)", accountID: accA)
    bridge.flush()

    XCTAssertEqual(store.snapshot.attentions.first(where: { $0.id == attA.id })?.status, "pending")
    XCTAssertNil(store.snapshot.digests.first(where: { $0.id == digestA.id })?.attentionReadAt)
    XCTAssertNil(store.snapshot.digests.first(where: { $0.id == digestB.id })?.attentionReadAt)
    XCTAssertEqual(store.pendingFocusCount, 1)
  }

  @MainActor
  func testUnrelatedPreferencesAndUnchangedContentSkipRewrite() throws {
    let (store, root) = try fixture()
    defer { store.stop(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let account = "synthetic-cache"
    store.snapshot.preferences.accountID = account
    let msg = Message(id: "m1", accountID: account, groupID: "g1@chatroom", senderID: "u1", sender: "同事A", text: "缓存测试", timestamp: 1_700_000_400_000)
    let digest = Digest(accountID: account, groupID: "g1@chatroom", groupName: "缓存群", text: "缓存摘要", count: 1, evidence: [msg], related: true, relevanceReason: "相关")
    store.snapshot.digests = [digest]

    // ExportPayload Equatable 应忽略 exportedAt
    let p1 = WatchBridgeService.ExportPayload(version: 1, accountID: account, exportedAt: 100, count: 0, items: [])
    let p2 = WatchBridgeService.ExportPayload(version: 1, accountID: account, exportedAt: 200, count: 0, items: [])
    XCTAssertEqual(p1, p2)

    let bridge = WatchBridgeService(store: store)
    bridge.start()
    defer { bridge.stop() }
    bridge.flush()

    let fileURL = store.disk.directory.appendingPathComponent(WatchBridgeService.fileName)
    let initialInode = try fileInode(at: fileURL)
    XCTAssertNotNil(store.attentionCache)

    // 无内容变化且非强制时不得重复落盘
    bridge.exportNow(force: false)
    bridge.flush()
    XCTAssertEqual(try fileInode(at: fileURL), initialInode)

    // 修改无关偏好（刘海宽度、免打扰、隐藏 Dock、模型）不得清空 attentionCache 或重写文件
    store.snapshot.preferences.notchCompactWidth = 280
    store.snapshot.preferences.dndUntil = Date().addingTimeInterval(3600)
    store.snapshot.preferences.hideDockIcon = true
    store.snapshot.preferences.model = "synthetic-model"
    XCTAssertNotNil(store.attentionCache)

    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.2))
    bridge.flush()
    XCTAssertEqual(try fileInode(at: fileURL), initialInode)

    // 强制导出才原子替换为新文件（新 inode）
    bridge.exportNow(force: true)
    bridge.flush()
    XCTAssertNotEqual(try fileInode(at: fileURL), initialInode)
  }

  @MainActor
  func testDirectoryPermissionTighteningAndZeroTmpLeakOnWriteFailure() throws {
    let (store, root) = try fixture()
    defer { store.stop(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let account = "synthetic-perms"
    store.snapshot.preferences.accountID = account

    // 1. 既有 0755 目录必须被自动收紧为 0700，文件为 0600
    let looseDir = root.appendingPathComponent("loose-dir", isDirectory: true)
    try FileManager.default.createDirectory(at: looseDir, withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: looseDir.path)
    XCTAssertEqual(try posixPermissions(at: looseDir), 0o755)

    let targetURL = looseDir.appendingPathComponent(WatchBridgeService.fileName)
    let bridge = WatchBridgeService(store: store, fileURL: targetURL)
    bridge.start()
    bridge.flush()
    bridge.stop()

    XCTAssertEqual(try posixPermissions(at: looseDir), 0o700)
    XCTAssertEqual(try posixPermissions(at: targetURL), 0o600)

    // 2. rename 失败（目标路径为非空目录）时绝不遗留 .tmp 文件，且不污染 lastWrittenPayload，恢复后可重试落盘
    let failParent = root.appendingPathComponent("fail-parent", isDirectory: true)
    let blockedTarget = failParent.appendingPathComponent(WatchBridgeService.fileName, isDirectory: true)
    try FileManager.default.createDirectory(at: blockedTarget, withIntermediateDirectories: true)
    try Data("blocker".utf8).write(to: blockedTarget.appendingPathComponent("keep"))

    let failBridge = WatchBridgeService(store: store, fileURL: blockedTarget)
    failBridge.start()
    failBridge.flush()
    store.log.flush()

    let entriesAfterFailure = try FileManager.default.contentsOfDirectory(atPath: failParent.path)
    XCTAssertFalse(entriesAfterFailure.contains(where: { $0.contains(".tmp.") }))
    XCTAssertTrue(try readOrdinaryEventLogs(in: store.log.directory).contains("手表关注摘要导出失败"))

    // 清除阻碍目录后非强制导出应立即重试成功
    try FileManager.default.removeItem(at: blockedTarget)
    failBridge.exportNow(force: false)
    failBridge.flush()
    failBridge.stop()

    XCTAssertTrue(FileManager.default.fileExists(atPath: blockedTarget.path))
    XCTAssertEqual(try posixPermissions(at: blockedTarget), 0o600)
    let recovered = try decodePayload(at: blockedTarget)
    XCTAssertEqual(recovered.accountID, account)
  }

  @MainActor
  func testMaxItemsTruncationPreservesTotalCount() throws {
    let (store, root) = try fixture()
    defer { store.stop(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let account = "synthetic-max"
    store.snapshot.preferences.accountID = account
    store.snapshot.digests = (1...15).map { idx in
      let msg = Message(
        id: "m-\(idx)", accountID: account, groupID: "g\(idx)@chatroom",
        senderID: "u\(idx)", sender: "同事\(idx)", text: "消息 \(idx)",
        timestamp: 1_700_000_500_000 + Int64(idx * 1000)
      )
      return Digest(
        accountID: account, groupID: "g\(idx)@chatroom", groupName: "群\(idx)",
        text: "摘要 \(idx)", count: 1, evidence: [msg],
        related: true, relevanceReason: "相关"
      )
    }

    let bridge = WatchBridgeService(store: store)
    let defaultPayload = bridge.buildPayload()
    XCTAssertEqual(defaultPayload.count, 15)
    XCTAssertEqual(defaultPayload.items.count, 12)

    let cappedPayload = bridge.buildPayload(maxItems: 4)
    XCTAssertEqual(cappedPayload.count, 15)
    XCTAssertEqual(cappedPayload.items.count, 4)
  }

  @MainActor
  func testStopFlushesPendingDebounceAndDistributedNotificationLifecycle() throws {
    let (store, root) = try fixture()
    defer { store.stop(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let account = "synthetic-dnc-\(UUID().uuidString)"
    store.snapshot.preferences.accountID = account

    let m1 = Message(id: "dnc-1", accountID: account, groupID: "g1@chatroom", senderID: "u1", sender: "同事1", text: "@你 通知1", timestamp: 1_700_000_600_000)
    let m2 = Message(id: "dnc-2", accountID: account, groupID: "g2@chatroom", senderID: "u2", sender: "同事2", text: "@你 通知2", timestamp: 1_700_000_601_000)
    let att1 = Attention(message: m1, groupName: "通知群1", title: "同事1 找你", reason: "@你", definite: true)
    let att2 = Attention(message: m2, groupName: "通知群2", title: "同事2 找你", reason: "@你", definite: true)
    store.snapshot.attentions = [att1, att2]

    let bridge = WatchBridgeService(store: store)
    // start() 前直接调用 scheduleExport() 必须安全忽略，不得残留 pendingExport 阻塞后续防抖导出
    bridge.scheduleExport()
    bridge.start()
    bridge.flush()

    let fileURL = store.disk.directory.appendingPathComponent(WatchBridgeService.fileName)
    XCTAssertEqual(try decodePayload(at: fileURL).count, 2)

    // 1. DistributedNotificationCenter 真实派发标记 att1 已阅
    DistributedNotificationCenter.default().postNotificationName(
      WatchBridgeService.markReadNotification,
      object: "response|\(att1.id)",
      userInfo: ["accountID": account],
      deliverImmediately: true
    )
    let dncDeadline = Date().addingTimeInterval(5.0)
    while store.pendingFocusCount > 1 && Date() < dncDeadline {
      RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
    }
    bridge.flush()
    XCTAssertEqual(store.pendingFocusCount, 1)
    XCTAssertEqual(try decodePayload(at: fileURL).count, 1)

    // 2. 群岛端标已阅触发 120ms 防抖后立即 stop()，必须同步冲刷最新快照落盘
    store.readFocusEntries([.response(att2)])
    bridge.stop()
    XCTAssertEqual(store.pendingFocusCount, 0)
    XCTAssertEqual(try decodePayload(at: fileURL).count, 0)

    // 3. stop() 之后调用 scheduleExport() 与收到 DistributedNotificationCenter 通知均不得响应
    let m3 = Message(id: "dnc-3", accountID: account, groupID: "g3@chatroom", senderID: "u3", sender: "同事3", text: "@你 停后通知", timestamp: 1_700_000_602_000)
    let att3 = Attention(message: m3, groupName: "停后群", title: "同事3 找你", reason: "@你", definite: true)
    store.snapshot.attentions.append(att3)
    XCTAssertEqual(store.pendingFocusCount, 1)
    bridge.scheduleExport()

    DistributedNotificationCenter.default().postNotificationName(
      WatchBridgeService.markReadNotification,
      object: "response|\(att3.id)",
      userInfo: ["accountID": account],
      deliverImmediately: true
    )
    RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.25))
    bridge.flush()
    XCTAssertEqual(store.pendingFocusCount, 1)
    XCTAssertEqual(store.snapshot.attentions.first(where: { $0.id == att3.id })?.status, "pending")
    XCTAssertEqual(try decodePayload(at: fileURL).count, 0)
  }

  @MainActor
  func testInvalidAndDuplicateEntryIDsAreIgnoredSafely() throws {
    let (store, root) = try fixture()
    defer { store.stop(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let account = "synthetic-invalid"
    store.snapshot.preferences.accountID = account
    let msg = Message(id: "inv-1", accountID: account, groupID: "g1@chatroom", senderID: "u1", sender: "同事1", text: "@你 消息", timestamp: 1_700_000_700_000)
    let att = Attention(message: msg, groupName: "有效群", title: "同事1 找你", reason: "@你", definite: true)
    store.snapshot.attentions = [att]

    let bridge = WatchBridgeService(store: store)
    bridge.start()
    defer { bridge.stop() }
    bridge.flush()

    for badID in ["", "   ", "w12345678", "summary|", "response|", "other|abc"] {
      bridge.handleMarkRead(entryID: badID)
    }
    bridge.flush()
    store.log.flush()

    XCTAssertEqual(store.pendingFocusCount, 1)
    let logsBefore = try readOrdinaryEventLogs(in: store.log.directory)
    XCTAssertFalse(logsBefore.contains("手表已阅"))

    // 正常标已阅一次后再重复调用相同 ID 保持幂等，不重复记录成功日志
    bridge.handleMarkRead(entryID: "response|\(att.id)")
    bridge.handleMarkRead(entryID: "response|\(att.id)")
    bridge.flush()
    store.log.flush()

    XCTAssertEqual(store.pendingFocusCount, 0)
    let logsAfter = try readOrdinaryEventLogs(in: store.log.directory)
    let markReadOccurrences = logsAfter.components(separatedBy: "\"事件\":\"手表已阅\"").count - 1
    XCTAssertEqual(markReadOccurrences, 1)
  }

  @MainActor
  func testPersistenceUnhealthyLogsWarningAndOrdinaryLogsNeverLeakChatContent() throws {
    // 1. persistenceHealthy == false 失败分支（覆盖直连条目与合并提醒兜底两条路径）
    let (brokenStore, brokenRoot) = try fixture(corruptDatabase: true)
    defer { brokenStore.stop(); brokenStore.log.flush(); try? FileManager.default.removeItem(at: brokenRoot) }

    XCTAssertFalse(brokenStore.persistenceHealthy)
    let account = "synthetic-unhealthy"
    brokenStore.snapshot.preferences.accountID = account

    let m1 = Message(id: "u-1", accountID: account, groupID: "g1@chatroom", senderID: "u1", sender: "同事1", text: "@你 独立", timestamp: 1_700_000_800_000)
    let m2 = Message(id: "u-2", accountID: account, groupID: "g2@chatroom", senderID: "u2", sender: "同事2", text: "@你 合并", timestamp: 1_700_000_801_000)
    let standaloneAtt = Attention(message: m1, groupName: "独立群", title: "独立提醒", reason: "@你", definite: true)
    let mergedAtt = Attention(message: m2, groupName: "合并群", title: "合并提醒", reason: "@你", definite: true)
    let coveringDigest = Digest(accountID: account, groupID: "g2@chatroom", groupName: "合并群", text: "覆盖摘要", count: 1, evidence: [m2], related: true, relevanceReason: "相关")

    brokenStore.snapshot.attentions = [standaloneAtt, mergedAtt]
    brokenStore.snapshot.digests = [coveringDigest]

    let brokenBridge = WatchBridgeService(
      store: brokenStore,
      fileURL: brokenRoot.appendingPathComponent("watch/\(WatchBridgeService.fileName)")
    )
    brokenBridge.start()
    brokenBridge.flush()

    brokenBridge.handleMarkRead(entryID: "response|\(standaloneAtt.id)")
    brokenBridge.handleMarkRead(entryID: "response|\(mergedAtt.id)")
    brokenBridge.flush()
    brokenBridge.stop()
    brokenStore.log.flush()

    XCTAssertEqual(brokenStore.snapshot.attentions.first(where: { $0.id == standaloneAtt.id })?.status, "pending")
    XCTAssertEqual(brokenStore.snapshot.attentions.first(where: { $0.id == mergedAtt.id })?.status, "pending")
    XCTAssertNil(brokenStore.snapshot.digests.first(where: { $0.id == coveringDigest.id })?.attentionReadAt)

    let brokenLogs = try readOrdinaryEventLogs(in: brokenStore.log.directory)
    XCTAssertTrue(brokenLogs.contains("手表已阅未生效"))
    XCTAssertFalse(brokenLogs.contains("已同步群岛状态"))

    // 2. 普通 EventLog 绝对不泄露任何群名、发送人、聊天正文、摘要文本、相关理由或原始 entryID
    let (store, root) = try fixture()
    defer { store.stop(); store.saveNow(); store.log.flush(); try? FileManager.default.removeItem(at: root) }

    let secretGroup = "机密测试群名_XYZ99"
    let secretSender = "机密发送人_XYZ99"
    let secretBody = "机密聊天正文_XYZ99"
    let secretSummary = "机密摘要正文_XYZ99"
    let secretReason = "机密相关理由_XYZ99"

    store.snapshot.preferences.accountID = "synthetic-privacy"
    let secretMsg = Message(
      id: "sec-1", accountID: "synthetic-privacy", groupID: "g-sec@chatroom",
      senderID: "u-sec", sender: secretSender, text: secretBody, timestamp: 1_700_000_900_000
    )
    let secretDigest = Digest(
      accountID: "synthetic-privacy", groupID: "g-sec@chatroom", groupName: secretGroup,
      text: secretSummary, count: 1, evidence: [secretMsg],
      related: true, relevanceReason: secretReason
    )
    store.snapshot.digests = [secretDigest]

    let privacyBridge = WatchBridgeService(store: store)
    privacyBridge.start()
    privacyBridge.flush()

    let entryID = "summary|\(secretDigest.id.uuidString)"
    privacyBridge.handleMarkRead(entryID: entryID)
    privacyBridge.flush()
    privacyBridge.stop()
    store.log.flush()

    let ordinaryLogs = try readOrdinaryEventLogs(in: store.log.directory)
    XCTAssertTrue(ordinaryLogs.contains("手表已阅"))
    XCTAssertTrue(ordinaryLogs.contains(EventLog.ref(entryID)))
    for secret in [secretGroup, secretSender, secretBody, secretSummary, secretReason, entryID] {
      XCTAssertFalse(ordinaryLogs.contains(secret), "普通运行日志不得包含敏感文本：\(secret)")
    }
  }
}
