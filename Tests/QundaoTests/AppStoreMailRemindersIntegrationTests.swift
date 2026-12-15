import Foundation
import QundaoCore
import XCTest
@testable import Qundao

private final class StubIntegrationMailSource: MailSourceProtocol, @unchecked Sendable {
  var running = true
  var headers: [MailHeaderItem] = []
  var bodiesByID: [String: String] = [:]
  private(set) var fetchHeadersCallCount = 0
  private(set) var launchCallCount = 0

  func isMailAppRunning() -> Bool { running }
  func launchMailApp() async -> Bool {
    launchCallCount += 1
    running = true
    return true
  }
  func fetchAccountNames() async throws -> [String] { ["合成邮箱"] }
  func fetchRecentHeaders(since cutoffDate: Date, maxCount: Int, accountFilter: Set<String>) async throws -> [MailHeaderItem] {
    fetchHeadersCallCount += 1
    return headers
  }
  func fetchMessageContent(messageID: String, accountName: String, mailboxName: String) async throws -> String {
    bodiesByID[MailURLBuilder.normalizeMessageID(messageID)] ?? "合成邮件正文"
  }
}

private final class StubIntegrationURLProtocol: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    let h = Self.lock.withLock { Self.handler }
    guard let h else {
      client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
      return
    }
    do {
      let (resp, data) = try h(request)
      client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    } catch {
      client?.urlProtocol(self, didFailWithError: error)
    }
  }

  override func stopLoading() {}
}

private final class StubIntegrationRemindersBackend: RemindersBackendProtocol, @unchecked Sendable {
  var auth: RemindersAuthState = .notDetermined
  var nextGrantedAuth: RemindersAuthState = .fullAccess
  private(set) var requestAccessCount = 0
  var calendars: [ReminderCalendarItem] = [
    ReminderCalendarItem(
      id: "cal-memo",
      title: "工作备忘",
      colorHex: "#E60012",
      sourceTitle: "iCloud",
      sourceIdentifier: "src-icloud",
      isDefault: true,
      allowsModifications: true
    )
  ]
  var reminders: [ReminderItem] = []
  private var seq = 1

  func authorizationStatus() -> RemindersAuthState { auth }
  func requestFullAccess() async throws -> RemindersAuthState {
    requestAccessCount += 1
    auth = nextGrantedAuth
    return auth
  }
  func availableSources() -> [ReminderSourceInfo] { [ReminderSourceInfo(id: "src-icloud", title: "iCloud")] }
  func fetchAll() async throws -> (calendars: [ReminderCalendarItem], reminders: [ReminderItem]) {
    guard auth.isAuthorized else { throw RemindersBackendError.notAuthorized }
    return (calendars, reminders)
  }
  func createReminder(_ draft: ReminderDraft) async throws -> ReminderItem {
    guard auth.isAuthorized else { throw RemindersBackendError.notAuthorized }
    let id = "int-rem-\(seq)"
    seq += 1
    let item = ReminderItem(
      id: id,
      externalId: "ext-\(id)",
      calendarId: draft.calendarId,
      title: draft.title,
      notes: draft.notes,
      urlString: draft.urlString,
      dueDate: draft.dueDate,
      hasTime: draft.hasTime,
      dueTimeHour: draft.dueTimeHour,
      dueTimeMinute: draft.dueTimeMinute,
      isUrgent: draft.isUrgent,
      recurrence: draft.recurrence,
      earlyReminder: draft.earlyReminder,
      priority: draft.priority,
      isCompleted: false,
      creationDate: Date()
    )
    reminders.insert(item, at: 0)
    return item
  }
  func updateReminder(_ item: ReminderItem) async throws -> ReminderItem {
    guard let idx = reminders.firstIndex(where: { $0.id == item.id }) else {
      throw RemindersBackendError.reminderNotFound
    }
    reminders[idx] = item
    return item
  }
  func deleteReminder(id: String) async throws {
    reminders.removeAll { $0.id == id }
  }
  func createCalendar(title: String, colorHex: String, sourceIdentifier: String?) async throws -> ReminderCalendarItem {
    let cal = ReminderCalendarItem(id: "cal-\(UUID().uuidString)", title: title, colorHex: colorHex, sourceTitle: "iCloud")
    calendars.append(cal)
    return cal
  }
  func updateCalendar(id: String, title: String, colorHex: String) async throws -> ReminderCalendarItem {
    guard let idx = calendars.firstIndex(where: { $0.id == id }) else { throw RemindersBackendError.calendarNotFound }
    calendars[idx].title = title
    calendars[idx].colorHex = colorHex
    return calendars[idx]
  }
  func deleteCalendar(id: String) async throws {
    calendars.removeAll { $0.id == id }
    reminders.removeAll { $0.calendarId == id }
  }
  func startObservingChanges(_ onChange: @escaping @Sendable () -> Void) {}
  func stopObservingChanges() {}
}

final class AppStoreMailRemindersIntegrationTests: XCTestCase {
  override func tearDown() {
    StubIntegrationURLProtocol.handler = nil
    super.tearDown()
  }

  @MainActor
  func testAppStoreIsolatesMailPersistencePreservesWeChatReadSemanticsAndWiresNotchCounts() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("qundao-appstore-mail-rem-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let suiteName = "cn.kiliter.qundao.test.integration.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer {
      defaults.removePersistentDomain(forName: suiteName)
      try? FileManager.default.removeItem(at: root)
    }

    let urlConfig = URLSessionConfiguration.ephemeral
    urlConfig.protocolClasses = [StubIntegrationURLProtocol.self]
    let session = URLSession(configuration: urlConfig)

    let mailSource = StubIntegrationMailSource()
    let stateDir = root.appendingPathComponent("state", isDirectory: true)
    let store = AppStore(
      disk: DiskStore(directory: stateDir),
      configFile: AppConfigFile(url: root.appendingPathComponent("config/config.toml")),
      log: EventLog(directory: root.appendingPathComponent("logs")),
      urlSession: session,
      mailSource: mailSource,
      userDefaults: defaults
    )
    defer {
      store.stop()
      store.stopGroupStateRefresh()
      store.saveNow()
      store.log.flush()
    }

    // 1. 验证工作空间页面顺序
    XCTAssertEqual(
      Array(Page.allCases.prefix(5)),
      [.attention, .mail, .reminders, .summary, .groups]
    )

    // 2. 验证 MailPersistence 被严格隔离在 DiskStore 同一临时目录内
    let mailRecord = MailRecord(
      messageID: "msg-001@synthetic.example.com",
      accountName: "合成邮箱",
      senderName: "合成财务",
      senderEmail: "fin@synthetic.example.com",
      subject: "请确认预算表",
      receivedAt: Date(),
      bodyText: "周五前回复确认预算表",
      category: MailCategory.needAction,
      summary: "需周五前确认预算表",
      notchStatus: .inNotch,
      todos: [MailExtractedTodo(title: "确认预算表", detail: "周五前回复", priority: "high")]
    )
    try store.mailStore.persistence.upsert(mailRecord)
    store.mailStore.loadFromDisk()
    XCTAssertTrue(
      FileManager.default.fileExists(atPath: stateDir.appendingPathComponent(MailPersistence.databaseName).path)
    )

    // 3. 验证 totalNotchFocusCount 合并微信待关注 + 刘海新邮件，而「一键已阅」绝不误删未确认邮件
    let account = "synthetic-acc"
    store.snapshot.preferences.accountID = account
    let wxMsg = Message(
      id: "wx-1",
      accountID: account,
      groupID: "proj@chatroom",
      senderID: "peer-1",
      sender: "合成同事",
      text: "@我 请看下接口",
      timestamp: 1_700_000_000_000
    )
    let wxAttention = Attention(
      message: wxMsg,
      groupName: "研发群",
      title: "合成同事 找你",
      reason: "@提及",
      definite: true
    )
    store.snapshot.attentions = [wxAttention]

    XCTAssertEqual(store.pendingFocusCount, 1)
    XCTAssertEqual(store.mailStore.notchMails.count, 1)
    XCTAssertEqual(store.totalNotchFocusCount, 2)

    // 执行微信「一键已阅」
    store.readFocusEntries(store.attentionEntries())
    XCTAssertEqual(store.pendingFocusCount, 0, "微信待关注应已阅清零")
    XCTAssertEqual(store.mailStore.notchMails.count, 1, "一键已阅严禁误清除刘海中未确认的新邮件")
    XCTAssertEqual(store.totalNotchFocusCount, 1)

    // 4. 验证实时新邮件推入刘海触发 onAttention，且被动记录模型异常不主动探活
    var attentionTriggered = 0
    store.onAttention = { attentionTriggered += 1 }
    store.cpaKey = "synthetic-openai-key"
    store.snapshot.preferences.model = "gpt-5.4"

    mailSource.headers = [
      MailHeaderItem(
        messageID: "msg-002@synthetic.example.com",
        accountName: "合成邮箱",
        senderName: "合成法务",
        senderEmail: "legal@synthetic.example.com",
        subject: "请确认保密协议",
        receivedAt: Date()
      )
    ]
    StubIntegrationURLProtocol.handler = { req in
      let inner = #"{"category":"需要处理","summary":"确认NDA条款","hasTodo":true,"todos":[{"title":"确认NDA第7条","detail":"核对零留存条款","dueDateISO":"2026-12-12","dueTimeHHMM":"18:00","priority":"high"}]}"#
      let payload: [String: Any] = [
        "status": "completed",
        "output": [
          [
            "type": "message",
            "content": [["type": "output_text", "text": inner]]
          ]
        ]
      ]
      let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      return (resp, try JSONSerialization.data(withJSONObject: payload))
    }

    await store.mailStore.pollOnce()
    XCTAssertEqual(attentionTriggered, 1, "新可行动邮件到达且非免打扰时应触发刘海提示")
    XCTAssertEqual(store.mailStore.notchMails.count, 2)
    XCTAssertEqual(store.totalNotchFocusCount, 2)

    // 5. 验证邮件分类模型 HTTP 401 被动记录到 upstreamHealth.summary
    mailSource.headers.append(
      MailHeaderItem(
        messageID: "msg-003@synthetic.example.com",
        accountName: "合成邮箱",
        senderName: "合成运维",
        senderEmail: "ops@synthetic.example.com",
        subject: "网关升级窗口确认",
        receivedAt: Date()
      )
    )
    StubIntegrationURLProtocol.handler = { req in
      let resp = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
      return (resp, Data(#"{"error":{"message":"invalid key"}}"#.utf8))
    }

    await store.mailStore.pollOnce()
    XCTAssertEqual(store.upstreamHealth.summary?.shortStatus, "鉴权失败")
    XCTAssertNotNil(store.error)
  }

  @MainActor
  func testStartWithRealtimeDisabledArmsPollingLoopSoLaterToggleOnImmediatelyPolls() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("qundao-appstore-toggle-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let suiteName = "cn.kiliter.qundao.test.toggle.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    // 模拟启动时用户曾关闭后台邮件实时监听
    defaults.set(false, forKey: "cn.kiliter.qundao.mail.realtimeEnabled")
    defer {
      defaults.removePersistentDomain(forName: suiteName)
      try? FileManager.default.removeItem(at: root)
    }

    let urlConfig = URLSessionConfiguration.ephemeral
    urlConfig.protocolClasses = [StubIntegrationURLProtocol.self]
    let session = URLSession(configuration: urlConfig)

    let mailSource = StubIntegrationMailSource()
    mailSource.headers = [
      MailHeaderItem(
        messageID: "toggle-on-001@synthetic.example.com",
        accountName: "合成邮箱",
        senderName: "合成产品",
        senderEmail: "pm@synthetic.example.com",
        subject: "开启实时开关后应立即抓取的新邮件",
        receivedAt: Date()
      )
    ]

    StubIntegrationURLProtocol.handler = { req in
      if req.url?.path.hasPrefix("/api/v1/") == true {
        if req.url?.path == "/api/v1/sessions" {
          let sessions = Data(#"{"status":"ok","account_id":"acc-1","items":[],"hasMore":false,"offset":0,"scanComplete":true}"#.utf8)
          let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
          return (resp, sessions)
        }
        throw URLError(.cancelled)
      }
      let inner = #"{"category":"需要处理","summary":"开启开关后即时分类","hasTodo":true,"todos":[{"title":"跟进产品需求","detail":"确认排期","dueDateISO":null,"dueTimeHHMM":null,"priority":"high"}]}"#
      let payload: [String: Any] = [
        "status": "completed",
        "output": [
          [
            "type": "message",
            "content": [["type": "output_text", "text": inner]]
          ]
        ]
      ]
      let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
      return (resp, try JSONSerialization.data(withJSONObject: payload))
    }

    let store = AppStore(
      disk: DiskStore(directory: root.appendingPathComponent("state", isDirectory: true)),
      configFile: AppConfigFile(url: root.appendingPathComponent("config/config.toml")),
      log: EventLog(directory: root.appendingPathComponent("logs")),
      urlSession: session,
      mailSource: mailSource,
      userDefaults: defaults
    )
    defer {
      store.stop()
      store.stopGroupStateRefresh()
      store.saveNow()
      store.log.flush()
    }

    store.alphaToken = "synthetic-alpha"
    store.cpaKey = "synthetic-openai-key"
    store.snapshot.preferences.accountID = "acc-1"
    store.snapshot.preferences.model = "gpt-5.4"

    XCTAssertFalse(store.mailStore.realtimeEnabled)

    // start() 在 realtimeEnabled == false 时调用 startRealtimePolling()：此时不发起任何 Apple Mail 读取，但已挂载轮询状态
    store.start()
    try await Task.sleep(nanoseconds: 60_000_000)
    XCTAssertEqual(mailSource.fetchHeadersCallCount, 0, "开关关闭期间绝不应轮询 Apple Mail")

    // 用户随后在设置中打开 realtimeEnabled，应立即唤醒后台轮询并将可行动邮件推入刘海
    store.mailStore.realtimeEnabled = true
    for _ in 0..<100 where store.mailStore.notchMails.isEmpty {
      try await Task.sleep(nanoseconds: 15_000_000)
    }

    XCTAssertGreaterThanOrEqual(mailSource.fetchHeadersCallCount, 1)
    XCTAssertEqual(store.mailStore.notchMails.count, 1)
    XCTAssertEqual(store.mailStore.notchMails.first?.subject, "开启实时开关后应立即抓取的新邮件")
  }

  @MainActor
  func testAddWeChatMemoAutoRequestsAccessUpdatesWatchedBadgePreservesUnreadAndEnforcesDeepLinkAccountIsolation() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("qundao-wechat-memo-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let suiteName = "cn.kiliter.qundao.test.wxmemo.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer {
      defaults.removePersistentDomain(forName: suiteName)
      try? FileManager.default.removeItem(at: root)
    }

    let backend = StubIntegrationRemindersBackend()
    let remStore = RemindersStore(backend: backend, defaults: defaults)
    let store = AppStore(
      disk: DiskStore(directory: root.appendingPathComponent("state", isDirectory: true)),
      configFile: AppConfigFile(url: root.appendingPathComponent("config/config.toml")),
      log: EventLog(directory: root.appendingPathComponent("logs")),
      remindersStore: remStore,
      mailSource: StubIntegrationMailSource(),
      userDefaults: defaults
    )
    defer {
      store.stop()
      store.stopGroupStateRefresh()
      store.saveNow()
      store.log.flush()
    }

    let account = "acc-alpha"
    let pendingGroup = "prod-team@chatroom"
    let viewedGroup = "arch-team@chatroom"
    store.snapshot.preferences.accountID = account

    let evidenceMsg = Message(
      id: "m-101",
      accountID: account,
      groupID: pendingGroup,
      senderID: "peer-pm",
      sender: "产品周工",
      text: "@我 请在周五前补齐鉴权流程图",
      timestamp: 1_700_000_100_000
    )
    let pendingDigest = Digest(
      accountID: account,
      groupID: pendingGroup,
      groupName: "产品研发群",
      text: "周五前补齐鉴权流程图并在群内同步评审结论。",
      count: 1,
      evidence: [evidenceMsg],
      related: true,
      relevanceReason: "明确提及本人"
    )
    var viewedDigest = Digest(
      accountID: account,
      groupID: viewedGroup,
      groupName: "架构评审群",
      text: "下周二核对 SQLite 索引压测基线。",
      count: 1,
      evidence: [],
      related: true,
      relevanceReason: "职责相关"
    )
    viewedDigest.attentionReadAt = Date()
    store.snapshot.digests = [pendingDigest, viewedDigest]

    // 1. 首次点击「加入备忘」在 .notDetermined 下自动请求 EventKit 权限并写入提醒，绝不改变群岛待阅或微信未读
    XCTAssertEqual(remStore.authState, .notDetermined)
    let seed = store.memoSeed(for: pendingDigest)
    let maybeCreated = await store.addWeChatMemo(seed)
    let created = try XCTUnwrap(maybeCreated)

    XCTAssertEqual(backend.requestAccessCount, 1)
    XCTAssertEqual(remStore.authState, .fullAccess)
    XCTAssertTrue(created.isWeChatLink)
    XCTAssertEqual(remStore.linkedReminder(forWeChatRecordID: pendingDigest.id.uuidString)?.id, created.id)
    XCTAssertEqual(remStore.watchedIncompleteCount, 1, "目标列表自动纳入监控时 待(n) 应立即递增")
    XCTAssertNil(store.snapshot.digests[0].attentionReadAt, "加入备忘不得自动把未阅微信摘要改成已阅")

    // 2. 幂等验证：同一摘要再次点击「加入备忘」返回同一条提醒，不重复创建
    let second = await store.addWeChatMemo(seed)
    XCTAssertEqual(second?.id, created.id)
    XCTAssertEqual(remStore.reminders.count, 1)

    // 3. 在待办事项 / 刘海中点击该提醒的 qundao://wechat 链接：待阅群跳转到「需要关注」并选中该群
    store.page = .reminders
    remStore.openURL(for: created.urlString)
    XCTAssertEqual(store.page, .attention)
    XCTAssertEqual(store.attentionGroupID, pendingGroup)

    // 4. 已阅群的 qundao://wechat 外部 URL 跳转到「群聊摘要」并选中该群
    let viewedURL = try XCTUnwrap(
      URL(string: WeChatDeepLinkBuilder.buildURLString(
        accountID: account,
        groupID: viewedGroup,
        recordID: viewedDigest.id.uuidString
      ))
    )
    XCTAssertTrue(store.handleOpenURL(viewedURL))
    XCTAssertEqual(store.page, .summary)
    XCTAssertEqual(store.summaryGroupID, viewedGroup)

    // 5. 跨账号 qundao://wechat URL 必须严格拦截，不得篡改当前选中群或泄露跨账号状态
    store.page = .reminders
    store.attentionGroupID = nil
    store.summaryGroupID = nil
    let foreignURL = try XCTUnwrap(
      URL(string: WeChatDeepLinkBuilder.buildURLString(
        accountID: "foreign-account",
        groupID: "secret@chatroom",
        recordID: "secret-rec"
      ))
    )
    XCTAssertTrue(store.handleOpenURL(foreignURL))
    XCTAssertEqual(store.page, .reminders)
    XCTAssertNil(store.attentionGroupID)
    XCTAssertNil(store.summaryGroupID)
    XCTAssertTrue(store.error?.contains("账号隔离") == true)

    // 6. 权限被拒绝时，addWeChatMemo 给出明确中文错误提示且不崩溃
    backend.auth = .denied
    remStore.authState = .denied
    let deniedResult = await store.addWeChatMemo(store.memoSeed(for: viewedDigest))
    XCTAssertNil(deniedResult)
    XCTAssertTrue(store.error?.contains("提醒事项") == true)
  }

  @MainActor
  func testDockVisibilityModeDefaultsLegacyCompatibilityRoundTripAndPageContainerClipping() throws {
    // 1. 全新配置与旧版 hideDockIcon == false 均默认升级为 .followWindow；旧版 hideDockIcon == true 兼容为 .alwaysHidden
    var prefs = Preferences()
    XCTAssertNil(prefs.dockVisibilityMode)
    XCTAssertEqual(prefs.effectiveDockVisibilityMode, .followWindow)

    prefs.hideDockIcon = false
    XCTAssertEqual(prefs.effectiveDockVisibilityMode, .followWindow)

    prefs.hideDockIcon = true
    XCTAssertEqual(prefs.effectiveDockVisibilityMode, .alwaysHidden)

    // 显式设置的 dockVisibilityMode 优先于旧版 hideDockIcon
    prefs.dockVisibilityMode = .followWindow
    XCTAssertEqual(prefs.effectiveDockVisibilityMode, .followWindow)

    prefs.dockVisibilityMode = .alwaysVisible
    XCTAssertEqual(prefs.effectiveDockVisibilityMode, .alwaysVisible)

    // 2. 验证 AppDelegate 激活策略矩阵：(mode, isMainWindowOpen) -> NSApplication.ActivationPolicy
    XCTAssertEqual(AppDelegate.resolvedActivationPolicy(mode: .followWindow, isMainWindowOpen: true), .regular)
    XCTAssertEqual(AppDelegate.resolvedActivationPolicy(mode: .followWindow, isMainWindowOpen: false), .accessory)
    XCTAssertEqual(AppDelegate.resolvedActivationPolicy(mode: .alwaysVisible, isMainWindowOpen: true), .regular)
    XCTAssertEqual(AppDelegate.resolvedActivationPolicy(mode: .alwaysVisible, isMainWindowOpen: false), .regular)
    XCTAssertEqual(AppDelegate.resolvedActivationPolicy(mode: .alwaysHidden, isMainWindowOpen: true), .accessory)
    XCTAssertEqual(AppDelegate.resolvedActivationPolicy(mode: .alwaysHidden, isMainWindowOpen: false), .accessory)

    // 3. 验证 SQLite 持久化往返与 PageContainerView clipsToBounds 裁剪保护
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("qundao-dock-clip-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let suiteName = "cn.kiliter.qundao.test.dockclip.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer {
      defaults.removePersistentDomain(forName: suiteName)
      try? FileManager.default.removeItem(at: root)
    }

    let stateDir = root.appendingPathComponent("state", isDirectory: true)
    let store = AppStore(
      disk: DiskStore(directory: stateDir),
      configFile: AppConfigFile(url: root.appendingPathComponent("config/config.toml")),
      log: EventLog(directory: root.appendingPathComponent("logs")),
      mailSource: StubIntegrationMailSource(),
      userDefaults: defaults
    )
    defer {
      store.stop()
      store.stopGroupStateRefresh()
      store.saveNow()
      store.log.flush()
    }

    store.update { $0.dockVisibilityMode = .followWindow }
    store.saveNow()
    let restored = try SnapshotPersistence(directory: stateDir).load()
    XCTAssertEqual(restored.preferences.dockVisibilityMode, .followWindow)
    XCTAssertEqual(restored.preferences.effectiveDockVisibilityMode, .followWindow)

    let container = PageContainerView(store: store)
    container.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
    XCTAssertTrue(container.wantsLayer)
    XCTAssertTrue(container.clipsToBounds)

    container.show(.reminders)
    XCTAssertEqual(container.subviews.count, 1)
    let mountedHost = try XCTUnwrap(container.subviews.first)
    XCTAssertTrue(mountedHost.wantsLayer)
    XCTAssertTrue(mountedHost.clipsToBounds)
  }

  @MainActor
  func testV2MailActiveProbeHealthSyncThreeStateReconciliationDefaultTodayAndSingleMessageMemo() async throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("qundao-v2-e2e-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let suiteName = "cn.kiliter.qundao.test.v2e2e.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer {
      defaults.removePersistentDomain(forName: suiteName)
      try? FileManager.default.removeItem(at: root)
    }

    let mailSource = StubIntegrationMailSource()
    mailSource.running = false
    let backend = StubIntegrationRemindersBackend()
    backend.auth = .fullAccess
    let remStore = RemindersStore(backend: backend, defaults: defaults)
    await remStore.refreshIncompleteBadgeIfAuthorized()

    let store = AppStore(
      disk: DiskStore(directory: root.appendingPathComponent("state", isDirectory: true)),
      configFile: AppConfigFile(url: root.appendingPathComponent("config/config.toml")),
      log: EventLog(directory: root.appendingPathComponent("logs")),
      remindersStore: remStore,
      mailSource: mailSource,
      userDefaults: defaults
    )
    defer {
      store.stop()
      store.stopGroupStateRefresh()
      store.saveNow()
      store.log.flush()
    }

    // 1. Apple Mail 主动探活同步到 AppStore.upstreamHealth.mail（邮件未开 -> 关闭监听清空 -> 启动重连恢复）
    XCTAssertTrue(store.mailStore.realtimeEnabled)
    await store.probeMail()
    XCTAssertEqual(store.upstreamHealth.mail?.shortStatus, "未运行")
    XCTAssertEqual(store.upstreamHealth.compactLabel, "邮件未开")

    store.mailStore.realtimeEnabled = false
    XCTAssertFalse(store.upstreamHealth.mailEnabled)
    XCTAssertNil(store.upstreamHealth.mail)
    XCTAssertFalse(store.upstreamHealth.hasIssue)

    store.mailStore.realtimeEnabled = true
    await store.probeMail()
    XCTAssertEqual(store.upstreamHealth.compactLabel, "邮件未开")

    await store.launchMailAndReconnect()
    XCTAssertEqual(mailSource.launchCallCount, 1)
    XCTAssertTrue(mailSource.running)
    XCTAssertNil(store.upstreamHealth.mail)
    XCTAssertFalse(store.upstreamHealth.hasIssue)

    // 2. 邮件添加待办默认落入「今天（当天）」，且与 RemindersStore 严格保持三态不分裂对账
    let incomingMail = MailRecord(
      messageID: "v2-mail-01@synthetic.example.com",
      accountName: "合成邮箱",
      senderName: "合成商务",
      senderEmail: "biz@synthetic.example.com",
      subject: "确认季度结算单",
      receivedAt: Date(),
      bodyText: "请核对附件结算单金额",
      summary: "核对季度结算单金额并反馈确认",
      lifecycleState: .deferred,
      dismissedFromNotch: false,
      todos: [MailExtractedTodo(title: "核对季度结算单", detail: "核对金额并反馈", priority: "high")]
    )
    try store.mailStore.persistence.upsert(incomingMail)
    store.mailStore.loadFromDisk()
    XCTAssertEqual(store.mailStore.notchMails.count, 1)
    XCTAssertEqual(store.mailStore.deferredMails.count, 1)

    await store.mailStore.addMailToReminders(mailID: incomingMail.id, remindersStore: store.remindersStore)
    XCTAssertEqual(store.mailStore.notchMails.count, 0)
    XCTAssertEqual(store.mailStore.deferredMails.count, 0)
    XCTAssertEqual(store.mailStore.addedMails.count, 1)

    let mailReminder = try XCTUnwrap(store.remindersStore.reminders.first)
    XCTAssertTrue(mailReminder.isDueToday(), "邮件添加待办未指定其他时间时必须默认落入今天（当天）")
    XCTAssertFalse(mailReminder.hasTime)
    XCTAssertEqual(store.remindersStore.watchedTodayCount, 1)
    XCTAssertEqual(store.remindersStore.watchedIncompleteCount, 1)

    // 关联提醒存在时调用 ignoreMail 不得产生「已忽略 + 仍存在提醒」的分裂状态
    store.mailStore.ignoreMail(incomingMail.id)
    XCTAssertEqual(store.mailStore.addedMails.count, 1)
    XCTAssertEqual(store.mailStore.ignoredMails.count, 0)

    // 在 RemindersStore 中删除该提醒后，AppStore 自动触发三态对账将该邮件退回「暂不处理」
    await store.remindersStore.deleteReminder(mailReminder.id)
    XCTAssertEqual(store.mailStore.addedMails.count, 0)
    XCTAssertEqual(store.mailStore.deferredMails.count, 1, "删除关联提醒后邮件必须自动退回暂不处理")
    XCTAssertEqual(store.mailStore.notchMails.count, 0, "退回暂不处理不应重新弹回刘海")
    XCTAssertEqual(store.remindersStore.watchedTodayCount, 0)

    // 3. 单条微信聊天原文气泡加入备忘：自动从正文推断提醒时间（“今晚” -> 今日 18:00），无时间线索则回退今天，支持显式预设覆盖
    store.snapshot.preferences.accountID = "acc-v2"
    let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
    let singleBubble = Message(
      id: "bubble-88",
      accountID: "acc-v2",
      groupID: "backend@chatroom",
      senderID: "peer-dev",
      sender: "后端赵工",
      text: "今晚发版前记得核对网关超时阈值",
      timestamp: nowMs
    )
    let bubbleSeed = store.memoSeed(forSingleMessage: singleBubble, groupName: "后端联调群")
    let maybeTodayMemo = await store.addWeChatMemo(bubbleSeed)
    let todayMemo = try XCTUnwrap(maybeTodayMemo)
    XCTAssertTrue(todayMemo.isDueToday(), "含『今晚』的当日微信消息应推断为今天提醒")
    XCTAssertTrue(todayMemo.hasTime)
    XCTAssertEqual(todayMemo.dueTimeHour, 18)
    XCTAssertEqual(todayMemo.dueTimeMinute, 0)
    XCTAssertEqual(store.remindersStore.linkedReminder(forWeChatRecordID: bubbleSeed.recordID)?.id, todayMemo.id)

    let plainBubble = Message(
      id: "bubble-88-plain",
      accountID: "acc-v2",
      groupID: "backend@chatroom",
      senderID: "peer-dev",
      sender: "后端赵工",
      text: "核对一下网关超时阈值配置",
      timestamp: nowMs + 1000
    )
    let plainSeed = store.memoSeed(forSingleMessage: plainBubble, groupName: "后端联调群")
    let maybePlainMemo = await store.addWeChatMemo(plainSeed)
    let plainMemo = try XCTUnwrap(maybePlainMemo)
    XCTAssertTrue(plainMemo.isDueToday(), "无时间线索的微信消息默认回退今天（当天）")
    XCTAssertFalse(plainMemo.hasTime)

    let secondBubble = Message(
      id: "bubble-89",
      accountID: "acc-v2",
      groupID: "backend@chatroom",
      senderID: "peer-qa",
      sender: "测试孙工",
      text: "明早九点前拉一下回归报告",
      timestamp: 1_700_000_600_000
    )
    let tomorrowSeed = store.memoSeed(forSingleMessage: secondBubble, groupName: "后端联调群")
    let maybeTomorrowMemo = await store.addWeChatMemo(tomorrowSeed, duePreset: .tomorrow09)
    let tomorrowMemo = try XCTUnwrap(maybeTomorrowMemo)
    XCTAssertFalse(tomorrowMemo.isDueToday())
    XCTAssertTrue(tomorrowMemo.hasTime)
    XCTAssertEqual(tomorrowMemo.dueTimeHour, 9)
    XCTAssertEqual(tomorrowMemo.dueTimeMinute, 0)

    // 验证「今 N | 待 M」双层切片：2 条在「今天就要处理完」（今晚 18:00 + 无时间线索默认今天），1 条在「后续待处理」
    XCTAssertEqual(store.remindersStore.watchedTodayCount, 2)
    XCTAssertEqual(store.remindersStore.watchedUpcomingReminders.count, 1)
    XCTAssertEqual(store.remindersStore.watchedIncompleteCount, 3)
  }
}
