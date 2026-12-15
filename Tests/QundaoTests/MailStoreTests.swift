import Foundation
import XCTest
@testable import Qundao
import QundaoCore

final class MailStoreTests: XCTestCase {
  private var tempDir: URL!
  private var suiteName: String!
  private var testDefaults: UserDefaults!

  override func setUpWithError() throws {
    try super.setUpWithError()
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("qundao-mailstore-v2-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

    suiteName = "cn.kiliter.qundao.mailstore.v2.tests.\(UUID().uuidString)"
    testDefaults = UserDefaults(suiteName: suiteName)!
    testDefaults.removePersistentDomain(forName: suiteName)

    MailStoreMockURLProtocol.reset()
  }

  override func tearDownWithError() throws {
    MailStoreMockURLProtocol.reset()
    if let suiteName {
      testDefaults?.removePersistentDomain(forName: suiteName)
    }
    if let tempDir {
      try? FileManager.default.removeItem(at: tempDir)
    }
    try super.tearDownWithError()
  }

  private func makeMockURLSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MailStoreMockURLProtocol.self]
    return URLSession(configuration: config)
  }

  @MainActor
  private func makeFixture(
    source: MailStoreMockSource,
    apiKey: String = "synthetic-test-cpa-key"
  ) -> (
    mailStore: MailStore,
    persistence: MailPersistence,
    remindersStore: RemindersStore,
    remindersBackend: MailStoreMockRemindersBackend,
    openedURLsBox: MailOpenedURLsBox
  ) {
    let persistence = MailPersistence(directory: tempDir)
    let session = makeMockURLSession()
    let openedBox = MailOpenedURLsBox()

    let mailStore = MailStore(
      persistence: persistence,
      source: source,
      modelConfigProvider: {
        (
          key: apiKey,
          baseURL: "https://api.openai.com/v1",
          model: CatalogModel.fallback(id: "gpt-5.4"),
          reasoning: ""
        )
      },
      urlSession: session,
      trace: nil,
      onFailure: nil,
      userDefaults: testDefaults,
      mailOpener: { url in
        openedBox.urls.append(url)
      }
    )

    let remindersBackend = MailStoreMockRemindersBackend()
    let remindersStore = RemindersStore(
      backend: remindersBackend,
      defaults: testDefaults,
      urlOpener: { url in
        openedBox.urls.append(url)
      }
    )

    return (mailStore, persistence, remindersStore, remindersBackend, openedBox)
  }

  // MARK: - V2 Tests

  @MainActor
  func testActiveProbeEmitsNotRunningAndPermissionDeniedAndClearsOnLaunchReconnect() async throws {
    let source = MailStoreMockSource(isRunning: false)
    source.headers = [
      MailHeaderItem(
        messageID: "20261210.194201.budget@corp.example.com",
        accountName: "工作邮箱 (iCloud)",
        mailboxName: "INBOX",
        senderName: "周敏",
        senderEmail: "zhoumin@corp.example.com",
        subject: "2027 Q1 研发云资源预算核对",
        receivedAt: Date()
      )
    ]

    MailStoreMockURLProtocol.responder = { _ in
      MailStoreMockURLProtocol.pureSummaryResponseJSON(
        summary: "财务已完成 Q1 预算初稿，请核对第 3 页额度并回复邮件。",
        todos: [
          [
            "title": "核对 Q1 云资源预算表第 3 页并回复周敏",
            "detail": "确认推理集群预留额度充足",
            "priority": "high",
          ]
        ]
      )
    }

    let (mailStore, _, _, _, _) = makeFixture(source: source)
    var healthEvents: [(UpstreamIssue?, Bool)] = []
    mailStore.onMailHealthChanged = { issue, probing in
      healthEvents.append((issue, probing))
    }

    // 1. Mail.app 未运行时 pollOnce() 不得拉起 Mail，但应上报 .mail「未运行」主动探活告警
    await mailStore.pollOnce()
    XCTAssertFalse(mailStore.isMailAppRunning)
    XCTAssertEqual(source.fetchHeadersCallCount, 0, "Mail.app 未启动时绝不能调用 AppleScript 拉起 Mail")
    XCTAssertEqual(mailStore.mailIssue?.kind, .mail)
    XCTAssertEqual(mailStore.mailIssue?.shortStatus, "未运行")
    XCTAssertFalse(healthEvents.isEmpty)

    // 2. Mail.app 运行但缺少自动化权限 (-1743) 时，主动探活上报「未授权」
    source.isRunning = true
    source.accountFetchErrorMessage = "execution error: Not authorized to send Apple events to Mail. (-1743)"
    await mailStore.probeMailNow()
    XCTAssertEqual(mailStore.mailIssue?.kind, .mail)
    XCTAssertEqual(mailStore.mailIssue?.shortStatus, "未授权")
    XCTAssertFalse(mailStore.isProbingMail)

    // 3. 启动并重连：清除告警、更新账户列表并立即拉取新邮件摘要入刘海
    source.isRunning = false
    source.accountFetchErrorMessage = nil
    source.simulateLaunchStartsMail = true
    await mailStore.launchMailAndReconnect()

    XCTAssertEqual(source.launchCallCount, 1)
    XCTAssertTrue(mailStore.isMailAppRunning)
    XCTAssertNil(mailStore.mailIssue, "探活恢复后必须立即清除 mailIssue")
    XCTAssertTrue(mailStore.availableAccounts.contains("工作邮箱 (iCloud)"))
    XCTAssertEqual(mailStore.notchMails.count, 1)
  }

  @MainActor
  func testRealtimePureSummaryPushesToNotchWhileInDeferredLifecycleAndDeduplicates() async throws {
    let source = MailStoreMockSource(isRunning: true)
    let now = Date()
    let budgetID = "20261210.194201.budget@corp.example.com"
    let digestID = "20261210.140000.newsletter@devweekly.example.com"

    source.headers = [
      MailHeaderItem(
        messageID: "<\(budgetID)>",
        accountName: "工作邮箱 (iCloud)",
        mailboxName: "INBOX",
        senderName: "周敏 (财务BP)",
        senderEmail: "zhoumin@corp.example.com",
        subject: "2027 Q1 研发云资源预算核对表",
        receivedAt: now
      ),
      MailHeaderItem(
        messageID: digestID,
        accountName: "工作邮箱 (iCloud)",
        mailboxName: "INBOX",
        senderName: "Swift Weekly",
        senderEmail: "digest@devweekly.example.com",
        subject: "Swift Weekly #214",
        receivedAt: now.addingTimeInterval(-600)
      ),
    ]

    MailStoreMockURLProtocol.responder = { requestBody in
      if requestBody.contains(budgetID) {
        return MailStoreMockURLProtocol.pureSummaryResponseJSON(
          summary: "财务已完成 Q1 预算初稿，请核对第 3 页推理额度并回复确认。",
          todos: [
            [
              "title": "核对 2027 Q1 研发云资源预算表并回复周敏",
              "detail": "确认 AI 推理集群额度并回复邮件",
              "priority": "high",
            ]
          ]
        )
      } else {
        return MailStoreMockURLProtocol.pureSummaryResponseJSON(
          summary: "技术周刊汇总了本周 Swift 并发与 macOS 视图布局优化文章。",
          todos: []
        )
      }
    }

    let (mailStore, persistence, _, _, _) = makeFixture(source: source)
    var notchTriggerCount = 0
    mailStore.onNewNotchMail = { notchTriggerCount += 1 }

    await mailStore.pollOnce()

    XCTAssertEqual(MailStoreMockURLProtocol.requestCount, 2)
    XCTAssertEqual(notchTriggerCount, 1)
    XCTAssertEqual(mailStore.records.count, 2)
    // V2: 纯摘要无分类（category 为空），新到邮件在刘海展示同时应用内状态即为 .deferred（暂不处理）
    for rec in mailStore.records {
      XCTAssertEqual(rec.category, "")
      XCTAssertEqual(rec.lifecycleState, .deferred)
      XCTAssertFalse(rec.dismissedFromNotch)
      XCTAssertTrue(rec.isVisibleInNotch)
    }
    XCTAssertEqual(mailStore.notchMails.count, 2)
    XCTAssertEqual(mailStore.deferredMails.count, 2)
    XCTAssertTrue(mailStore.addedMails.isEmpty)
    XCTAssertTrue(mailStore.ignoredMails.isEmpty)

    // 二次轮询与重载按 Message-ID 严格去重（0 重复调用 LLM）
    await mailStore.pollOnce()
    XCTAssertEqual(MailStoreMockURLProtocol.requestCount, 2)

    let reloadedStore = MailStore(
      persistence: persistence,
      source: source,
      modelConfigProvider: mailStore.modelConfigProvider,
      urlSession: makeMockURLSession(),
      userDefaults: testDefaults,
      mailOpener: nil
    )
    XCTAssertEqual(reloadedStore.records.count, 2)
    XCTAssertEqual(reloadedStore.notchMails.count, 2)
    await reloadedStore.pollOnce()
    XCTAssertEqual(MailStoreMockURLProtocol.requestCount, 2)
  }

  @MainActor
  func testScanRecentDaysStashesPureSummariesIntoDeferredWithoutFloodingNotch() async throws {
    let source = MailStoreMockSource(isRunning: true)
    let now = Date()
    source.headers = [
      MailHeaderItem(
        messageID: "20261206.162000.retro@corp.example.com",
        accountName: "企业邮箱 (Exchange)",
        mailboxName: "INBOX",
        senderName: "PMO 项目管理办",
        senderEmail: "pmo@corp.example.com",
        subject: "月度研发效能复盘材料收集",
        receivedAt: now.addingTimeInterval(-3 * 86_400)
      ),
      MailHeaderItem(
        messageID: "20261208.103000.arch@corp.example.com",
        accountName: "企业邮箱 (Exchange)",
        mailboxName: "INBOX",
        senderName: "陈工 (架构组)",
        senderEmail: "chengong@corp.example.com",
        subject: "SQLite WAL 分页压测报告补充",
        receivedAt: now.addingTimeInterval(-2 * 86_400)
      ),
    ]

    MailStoreMockURLProtocol.responder = { _ in
      MailStoreMockURLProtocol.pureSummaryResponseJSON(
        summary: "历史邮件纯内容摘要，供用户在邮件待办页按需转入提醒事项。",
        todos: [
          [
            "title": "提交复盘与压测材料",
            "detail": "整理数据并回复邮件",
            "priority": "medium",
          ]
        ]
      )
    }

    let (mailStore, _, _, _, _) = makeFixture(source: source)
    var notchTriggerCount = 0
    mailStore.onNewNotchMail = { notchTriggerCount += 1 }

    await mailStore.scanRecentDays(7)

    XCTAssertFalse(mailStore.isScanning)
    XCTAssertEqual(mailStore.scanProgress, 1.0, accuracy: 0.001)
    XCTAssertEqual(notchTriggerCount, 0, "手动扫描近 N 天历史邮件不得推入顶部刘海")
    XCTAssertTrue(mailStore.notchMails.isEmpty)
    XCTAssertEqual(mailStore.deferredMails.count, 2)
    XCTAssertTrue(mailStore.deferredMails.allSatisfy { $0.dismissedFromNotch && $0.category.isEmpty })
  }

  @MainActor
  func testDefaultTodayReminderCreationPresetsAndStrictThreeStateInvariants() async throws {
    let source = MailStoreMockSource(isRunning: true)
    let now = Date()
    let firstMsgID = "20261210.194201.budget@corp.example.com"
    let secondMsgID = "20261210.181533.sec-audit@sec.example.com"

    source.headers = [
      MailHeaderItem(
        messageID: "<\(firstMsgID)>",
        accountName: "工作邮箱",
        mailboxName: "INBOX",
        senderName: "周敏",
        senderEmail: "zhoumin@corp.example.com",
        subject: "Q1 云资源预算确认",
        receivedAt: now
      ),
      MailHeaderItem(
        messageID: secondMsgID,
        accountName: "企业邮箱",
        mailboxName: "INBOX",
        senderName: "安全合规中心",
        senderEmail: "sec@corp.example.com",
        subject: "网关 TLS 证书续签排查",
        receivedAt: now.addingTimeInterval(-120)
      ),
    ]

    // LLM 返回明确 dueDateISO + dueTimeHHMM 时，默认添加待办应自动采用该推断时间；显式传 .today 才覆盖为今天。
    MailStoreMockURLProtocol.responder = { _ in
      MailStoreMockURLProtocol.pureSummaryResponseJSON(
        summary: "请核对明细并邮件回复确认。",
        todos: [
          [
            "title": "核对预算表并回复邮件",
            "detail": "确认推理集群额度充足",
            "dueDateISO": "2030-05-20",
            "dueTimeHHMM": "18:00",
            "priority": "high",
          ]
        ]
      )
    }

    let (mailStore, persistence, remindersStore, remindersBackend, openedBox) = makeFixture(source: source)
    await remindersStore.refresh(showToast: false)
    await mailStore.pollOnce()
    XCTAssertEqual(mailStore.notchMails.count, 2)

    let firstRecord = try XCTUnwrap(mailStore.records.first(where: { $0.messageID == firstMsgID }))
    let secondRecord = try XCTUnwrap(mailStore.records.first(where: { $0.messageID == secondMsgID }))

    // 1. 默认添加待办（duePreset == nil）-> 自动采用 AI 推断出的 2030-05-20 18:00，并计入 待 M
    await mailStore.addMailToReminders(mailID: firstRecord.id, remindersStore: remindersStore)

    let createdInferred = try XCTUnwrap(remindersBackend.createdReminders.first)
    let expectedDeepLink = "message://%3C20261210.194201.budget@corp.example.com%3E"
    XCTAssertEqual(createdInferred.urlString, expectedDeepLink)
    XCTAssertTrue(createdInferred.notes.contains(expectedDeepLink))
    XCTAssertTrue(createdInferred.hasTime, "应采用 AI 推断的具体时刻")
    XCTAssertEqual(createdInferred.dueTimeHour, 18)
    XCTAssertEqual(createdInferred.dueTimeMinute, 0)
    XCTAssertEqual(
      createdInferred.dueDate,
      FastTimeParser.parseISODate("2030-05-20"),
      "默认添加待办应自动采用邮件推断出的截止日期"
    )
    XCTAssertEqual(remindersStore.watchedTodayCount, 0)
    XCTAssertEqual(remindersStore.watchedIncompleteCount, 1)

    var updatedFirst = try XCTUnwrap(mailStore.records.first(where: { $0.id == firstRecord.id }))
    XCTAssertEqual(updatedFirst.lifecycleState, .added)
    XCTAssertTrue(updatedFirst.dismissedFromNotch)
    XCTAssertEqual(mailStore.addedMails.count, 1)
    XCTAssertEqual(mailStore.deferredMails.count, 1)

    // 2. 严格三态不变量：已添加待办的邮件调用 ignoreMail / deferMail / restoreMail 均严禁产生状态分裂！
    mailStore.ignoreMail(updatedFirst.id)
    XCTAssertEqual(
      mailStore.records.first(where: { $0.id == updatedFirst.id })?.lifecycleState,
      .added,
      "存在关联提醒事项时严禁把邮件改成 .ignored 造成状态分裂"
    )
    mailStore.deferMail(updatedFirst.id)
    XCTAssertEqual(
      mailStore.records.first(where: { $0.id == updatedFirst.id })?.lifecycleState,
      .added,
      "存在关联提醒事项时严禁把邮件退回 .deferred 造成『暂不处理 + 已写入提醒』分裂"
    )

    // 3. 在待办页删除该关联提醒后对账 -> 自动干净退回 .deferred（暂不处理）
    await remindersStore.deleteReminder(createdInferred.id)
    mailStore.reconcileWithReminders(remindersStore)
    updatedFirst = try XCTUnwrap(mailStore.records.first(where: { $0.id == updatedFirst.id }))
    XCTAssertEqual(updatedFirst.lifecycleState, .deferred, "删除全部关联提醒后应自动退回暂不处理")
    XCTAssertTrue(updatedFirst.todos.allSatisfy { $0.addedReminderID == nil })
    XCTAssertEqual(remindersStore.watchedTodayCount, 0)

    // 4. 指定「明天 09:00」预设添加到待办 -> 计入 待 M 但不计入 今 N；随后测试一键「撤销待办并退回暂不处理」
    await mailStore.addMailToReminders(
      mailID: secondRecord.id,
      duePreset: .tomorrow09,
      remindersStore: remindersStore
    )
    let createdTomorrow = try XCTUnwrap(remindersBackend.createdReminders.last)
    XCTAssertTrue(createdTomorrow.hasTime)
    XCTAssertEqual(createdTomorrow.dueTimeHour, 9)
    XCTAssertFalse(createdTomorrow.isDueToday())
    XCTAssertEqual(remindersStore.watchedTodayCount, 0)
    XCTAssertEqual(remindersStore.watchedIncompleteCount, 1)
    XCTAssertEqual(mailStore.records.first(where: { $0.id == secondRecord.id })?.lifecycleState, .added)

    await mailStore.revokeMailTodosAndReturnToDeferred(
      mailID: secondRecord.id,
      remindersStore: remindersStore
    )
    XCTAssertEqual(remindersStore.watchedIncompleteCount, 0, "撤销待办必须同时从提醒事项移除关联待办")
    XCTAssertEqual(mailStore.records.first(where: { $0.id == secondRecord.id })?.lifecycleState, .deferred)

    // 5. 无关联提醒的邮件可正常在 暂不处理 <-> 已忽略 之间流转，并落盘持久化
    mailStore.ignoreMail(secondRecord.id)
    XCTAssertEqual(mailStore.records.first(where: { $0.id == secondRecord.id })?.lifecycleState, .ignored)
    XCTAssertEqual(mailStore.ignoredMails.count, 1)

    mailStore.restoreMail(secondRecord.id)
    XCTAssertEqual(mailStore.records.first(where: { $0.id == secondRecord.id })?.lifecycleState, .deferred)
    XCTAssertTrue(mailStore.ignoredMails.isEmpty)

    let persisted = try persistence.loadAll()
    XCTAssertTrue(persisted.allSatisfy { $0.lifecycleState == .deferred })

    mailStore.openOriginalMail(updatedFirst)
    XCTAssertEqual(openedBox.urls.last?.absoluteString, expectedDeepLink)
  }

  @MainActor
  func testManualTodoEditingZeroTodoFallbackAndPassiveMissingKeyHandling() async throws {
    let source = MailStoreMockSource(isRunning: true)
    let msgID = "20261210.201500.notice@corp.example.com"
    source.headers = [
      MailHeaderItem(
        messageID: msgID,
        accountName: "工作邮箱",
        mailboxName: "INBOX",
        senderName: "行政中心",
        senderEmail: "admin@corp.example.com",
        subject: "年度办公设备盘点登记通知",
        receivedAt: Date()
      )
    ]

    let (noKeyStore, _, _, _, _) = makeFixture(source: source, apiKey: "   ")
    await noKeyStore.pollOnce()
    XCTAssertEqual(MailStoreMockURLProtocol.requestCount, 0)
    XCTAssertNotNil(noKeyStore.lastError)
    XCTAssertTrue(noKeyStore.records.isEmpty)

    MailStoreMockURLProtocol.responder = { _ in
      MailStoreMockURLProtocol.pureSummaryResponseJSON(
        summary: "请各部门核对名下办公显示器与测试机资产编号。",
        todos: []
      )
    }

    let (mailStore, _, remindersStore, remindersBackend, _) = makeFixture(source: source)
    await mailStore.pollOnce()
    let record = try XCTUnwrap(mailStore.records.first)
    XCTAssertEqual(record.lifecycleState, .deferred)
    XCTAssertTrue(record.todos.isEmpty)

    // 0-todo 邮件直接添加时自动补一条今日待办并进入 .added
    await mailStore.addMailToReminders(mailID: record.id, remindersStore: remindersStore)
    XCTAssertEqual(remindersBackend.createdReminders.count, 1)
    var updated = try XCTUnwrap(mailStore.records.first)
    XCTAssertEqual(updated.lifecycleState, .added)
    XCTAssertEqual(updated.todos.count, 1)

    // 在已添加邮件上手动再补第 2 条待办并单独插入
    let extra = try XCTUnwrap(mailStore.appendManualTodo(mailID: updated.id, defaultCalendarID: "cal-mail"))
    var editedExtra = extra
    editedExtra.title = "登记 MacBook 测试机序列号"
    editedExtra.priority = "low"
    mailStore.updateTodo(mailID: updated.id, todo: editedExtra)

    await mailStore.addMailToReminders(
      mailID: updated.id,
      specificTodoID: editedExtra.id,
      remindersStore: remindersStore
    )
    XCTAssertEqual(remindersBackend.createdReminders.count, 2)
    XCTAssertEqual(remindersBackend.createdReminders.last?.title, "登记 MacBook 测试机序列号")
    XCTAssertEqual(remindersBackend.createdReminders.last?.priority, .low)
    updated = try XCTUnwrap(mailStore.records.first)
    XCTAssertEqual(updated.lifecycleState, .added)
  }

  @MainActor
  func testDoubleClickAddMailToRemindersIsReentrancySafeAndCreatesSingleReminder() async throws {
    let source = MailStoreMockSource(isRunning: true)
    source.headers = [
      MailHeaderItem(
        messageID: "20261210.210500.doubleclick@corp.example.com",
        accountName: "工作邮箱",
        mailboxName: "INBOX",
        senderName: "周敏",
        senderEmail: "zhoumin@corp.example.com",
        subject: "双击防重入测试邮件",
        receivedAt: Date()
      )
    ]

    MailStoreMockURLProtocol.responder = { _ in
      MailStoreMockURLProtocol.pureSummaryResponseJSON(
        summary: "测试快速连续点击添加提醒不产生重复记录。",
        todos: [
          [
            "title": "验证防重入写入提醒事项",
            "detail": "仅应创建一条 EventKit 提醒",
            "priority": "high",
          ]
        ]
      )
    }

    let (mailStore, _, remindersStore, remindersBackend, _) = makeFixture(source: source)
    remindersBackend.createDelayNanoseconds = 35_000_000
    await mailStore.pollOnce()
    let record = try XCTUnwrap(mailStore.records.first)

    async let firstTap: Void = mailStore.addMailToReminders(mailID: record.id, remindersStore: remindersStore)
    async let secondTap: Void = mailStore.addMailToReminders(mailID: record.id, remindersStore: remindersStore)
    _ = await (firstTap, secondTap)

    XCTAssertEqual(remindersBackend.createdReminders.count, 1, "并发重复点击不得在 EventKit 创建重复提醒")
    XCTAssertEqual(mailStore.records.first?.lifecycleState, .added)
  }

  @MainActor
  func testScanRecentDaysWaitsForInFlightPollOnceWithoutDuplicateLLMOrNotchVisibilityOverwrite() async throws {
    let source = MailStoreMockSource(isRunning: true)
    source.contentFetchDelayNanoseconds = 40_000_000
    let now = Date()
    let recentID = "20261210.210800.live@corp.example.com"
    let historicalID = "20261207.100000.history@corp.example.com"

    source.headers = [
      MailHeaderItem(
        messageID: recentID,
        accountName: "工作邮箱",
        mailboxName: "INBOX",
        senderName: "王总监",
        senderEmail: "wang@corp.example.com",
        subject: "实时新到邮件",
        receivedAt: now
      ),
      MailHeaderItem(
        messageID: historicalID,
        accountName: "工作邮箱",
        mailboxName: "INBOX",
        senderName: "PMO",
        senderEmail: "pmo@corp.example.com",
        subject: "3 天前历史邮件",
        receivedAt: now.addingTimeInterval(-3 * 86_400)
      ),
    ]

    MailStoreMockURLProtocol.responder = { _ in
      MailStoreMockURLProtocol.pureSummaryResponseJSON(
        summary: "需要跟进处理。",
        todos: [
          [
            "title": "跟进事项",
            "detail": "处理邮件内容",
            "priority": "high",
          ]
        ]
      )
    }

    let (mailStore, _, _, _, _) = makeFixture(source: source)
    let pollTask = Task { @MainActor in
      await mailStore.pollOnce()
    }
    try await Task.sleep(nanoseconds: 12_000_000)

    await mailStore.scanRecentDays(7)
    await pollTask.value

    XCTAssertEqual(MailStoreMockURLProtocol.requestCount, 2, "重叠的轮询与近 7 天扫描对同一邮件不得重复请求 LLM")
    let recentRecord = try XCTUnwrap(mailStore.records.first(where: { $0.messageID == recentID }))
    let historicalRecord = try XCTUnwrap(mailStore.records.first(where: { $0.messageID == historicalID }))
    XCTAssertTrue(recentRecord.isVisibleInNotch, "实时轮询新邮件的刘海展示状态不得被随后扫描覆盖")
    XCTAssertFalse(historicalRecord.isVisibleInNotch)
    XCTAssertEqual(historicalRecord.lifecycleState, .deferred)
  }
}

// MARK: - Test Doubles

private final class MailOpenedURLsBox: @unchecked Sendable {
  var urls: [URL] = []
}

private final class MailStoreMockSource: MailSourceProtocol, @unchecked Sendable {
  private let lock = NSLock()
  private var _isRunning: Bool
  var accounts: [String] = ["工作邮箱 (iCloud)", "企业邮箱 (Exchange)"]
  var accountFetchErrorMessage: String?
  var simulateLaunchStartsMail: Bool = false
  var headers: [MailHeaderItem] = []
  var bodies: [String: String] = [:]
  var contentFetchDelayNanoseconds: UInt64 = 0

  private(set) var fetchHeadersCallCount: Int = 0
  private(set) var fetchContentCallCount: Int = 0
  private(set) var launchCallCount: Int = 0

  init(isRunning: Bool) {
    self._isRunning = isRunning
  }

  var isRunning: Bool {
    get { lock.withLock { _isRunning } }
    set { lock.withLock { _isRunning = newValue } }
  }

  func isMailAppRunning() -> Bool {
    isRunning
  }

  func launchMailApp() async -> Bool {
    lock.withLock {
      launchCallCount += 1
      if simulateLaunchStartsMail {
        _isRunning = true
      }
      return _isRunning
    }
  }

  func fetchAccountNames() async throws -> [String] {
    try lock.withLock {
      if let err = accountFetchErrorMessage {
        throw AppFailure.message(err)
      }
      return accounts
    }
  }

  func fetchRecentHeaders(
    since cutoffDate: Date,
    maxCount: Int,
    accountFilter: Set<String>
  ) async throws -> [MailHeaderItem] {
    lock.withLock {
      fetchHeadersCallCount += 1
      let filtered = headers.filter { item in
        guard item.receivedAt >= cutoffDate else { return false }
        if !accountFilter.isEmpty && !accountFilter.contains(item.accountName) {
          return false
        }
        return true
      }
      return Array(filtered.prefix(maxCount))
    }
  }

  func fetchMessageContent(messageID: String, accountName: String, mailboxName: String) async throws -> String {
    let (delay, text): (UInt64, String) = lock.withLock {
      fetchContentCallCount += 1
      let normalized = MailURLBuilder.normalizeMessageID(messageID)
      let body = bodies[messageID] ?? bodies[normalized] ?? "合成邮件正文：\(normalized)"
      return (contentFetchDelayNanoseconds, body)
    }
    if delay > 0 {
      try await Task.sleep(nanoseconds: delay)
    }
    return text
  }
}

private final class MailStoreMockURLProtocol: URLProtocol {
  private static let lock = NSLock()
  private static var _requestCount: Int = 0
  static var responder: ((String) -> Data)?

  static var requestCount: Int {
    lock.withLock { _requestCount }
  }

  static func reset() {
    lock.withLock {
      _requestCount = 0
      responder = nil
    }
  }

  static func pureSummaryResponseJSON(
    summary: String,
    todos: [[String: Any]]
  ) -> Data {
    let innerObj: [String: Any] = [
      "summary": summary,
      "hasTodo": !todos.isEmpty,
      "todos": todos,
    ]
    let innerData = try! JSONSerialization.data(withJSONObject: innerObj)
    let innerString = String(decoding: innerData, as: UTF8.self)
    let envelope: [String: Any] = [
      "id": "resp_test_\(UUID().uuidString)",
      "status": "completed",
      "output": [
        [
          "type": "message",
          "content": [
            [
              "type": "output_text",
              "text": innerString,
            ]
          ],
        ]
      ],
    ]
    return try! JSONSerialization.data(withJSONObject: envelope)
  }

  override class func canInit(with request: URLRequest) -> Bool {
    true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let bodyString = Self.extractBodyString(from: request)
    let currentResponder: ((String) -> Data)? = Self.lock.withLock {
      Self._requestCount += 1
      return Self.responder
    }

    let payload = currentResponder?(bodyString)
      ?? Self.pureSummaryResponseJSON(summary: "默认测试邮件纯内容摘要", todos: [])

    let response = HTTPURLResponse(
      url: request.url ?? URL(string: "https://api.openai.com/v1/responses")!,
      statusCode: 200,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: payload)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  private static func extractBodyString(from request: URLRequest) -> String {
    if let data = request.httpBody {
      return String(decoding: data, as: UTF8.self)
    }
    guard let stream = request.httpBodyStream else { return "" }
    stream.open()
    defer { stream.close() }
    var buffer = [UInt8](repeating: 0, count: 4096)
    var data = Data()
    while stream.hasBytesAvailable {
      let read = stream.read(&buffer, maxLength: buffer.count)
      if read > 0 {
        data.append(buffer, count: read)
      } else {
        break
      }
    }
    return String(decoding: data, as: UTF8.self)
  }
}

private final class MailStoreMockRemindersBackend: RemindersBackendProtocol {
  var calendars: [ReminderCalendarItem] = [
    ReminderCalendarItem(
      id: "cal-mail",
      title: "邮件待办",
      colorHex: "#E60012",
      sourceTitle: "iCloud",
      sourceIdentifier: "src-icloud",
      isDefault: true,
      allowsModifications: true
    )
  ]
  var createdReminders: [ReminderItem] = []
  var createDelayNanoseconds: UInt64 = 0

  func authorizationStatus() -> RemindersAuthState {
    .fullAccess
  }

  func requestFullAccess() async throws -> RemindersAuthState {
    .fullAccess
  }

  func availableSources() -> [ReminderSourceInfo] {
    [ReminderSourceInfo(id: "src-icloud", title: "iCloud")]
  }

  func fetchAll() async throws -> (calendars: [ReminderCalendarItem], reminders: [ReminderItem]) {
    (calendars, createdReminders)
  }

  func createReminder(_ draft: ReminderDraft) async throws -> ReminderItem {
    if createDelayNanoseconds > 0 {
      try await Task.sleep(nanoseconds: createDelayNanoseconds)
    }
    let id = "rem-\(createdReminders.count + 1)"
    let item = ReminderItem(
      id: id,
      externalId: "ek-\(id)",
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
      creationDate: Date(),
      lastModifiedDate: Date()
    )
    createdReminders.append(item)
    return item
  }

  func updateReminder(_ item: ReminderItem) async throws -> ReminderItem {
    if let idx = createdReminders.firstIndex(where: { $0.id == item.id }) {
      createdReminders[idx] = item
    }
    return item
  }

  func deleteReminder(id: String) async throws {
    createdReminders.removeAll { $0.id == id }
  }

  func createCalendar(title: String, colorHex: String, sourceIdentifier: String?) async throws -> ReminderCalendarItem {
    let created = ReminderCalendarItem(
      id: "cal-\(calendars.count + 1)",
      title: title,
      colorHex: colorHex,
      sourceTitle: "iCloud",
      sourceIdentifier: sourceIdentifier ?? "src-icloud",
      isDefault: false,
      allowsModifications: true
    )
    calendars.append(created)
    return created
  }

  func updateCalendar(id: String, title: String, colorHex: String) async throws -> ReminderCalendarItem {
    guard let idx = calendars.firstIndex(where: { $0.id == id }) else {
      throw RemindersBackendError.calendarNotFound
    }
    calendars[idx].title = title
    calendars[idx].colorHex = colorHex
    return calendars[idx]
  }

  func deleteCalendar(id: String) async throws {
    calendars.removeAll { $0.id == id }
  }

  func startObservingChanges(_ onChange: @escaping @Sendable () -> Void) {}
  func stopObservingChanges() {}
}
