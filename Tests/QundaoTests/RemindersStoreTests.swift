import AppKit
import Foundation
import QundaoCore
import SwiftUI
import XCTest
@testable import Qundao

private final class MockRemindersBackend: RemindersBackendProtocol, @unchecked Sendable {
  var auth: RemindersAuthState = .fullAccess
  var sources: [ReminderSourceInfo] = [
    ReminderSourceInfo(id: "src-icloud", title: "iCloud"),
    ReminderSourceInfo(id: "src-local", title: "我的 Mac"),
  ]
  var calendars: [ReminderCalendarItem] = []
  var reminders: [ReminderItem] = []
  var createDelayNanoseconds: UInt64 = 0
  private(set) var createCallCount = 0
  private(set) var fetchCallCount = 0
  private var nextReminderSeq = 1
  private var nextCalendarSeq = 1
  private var changeHandler: (@Sendable () -> Void)?

  func authorizationStatus() -> RemindersAuthState {
    auth
  }

  func requestFullAccess() async throws -> RemindersAuthState {
    auth = .fullAccess
    return auth
  }

  func availableSources() -> [ReminderSourceInfo] {
    sources
  }

  func fetchAll() async throws -> (calendars: [ReminderCalendarItem], reminders: [ReminderItem]) {
    guard auth.isAuthorized else { throw RemindersBackendError.notAuthorized }
    fetchCallCount += 1
    return (calendars, reminders)
  }

  func createReminder(_ draft: ReminderDraft) async throws -> ReminderItem {
    guard auth.isAuthorized else { throw RemindersBackendError.notAuthorized }
    createCallCount += 1
    if createDelayNanoseconds > 0 {
      try? await Task.sleep(nanoseconds: createDelayNanoseconds)
    }
    let id = "mock-rem-\(nextReminderSeq)"
    nextReminderSeq += 1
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
      creationDate: Date(timeIntervalSince1970: 1_700_000_000 + Double(nextReminderSeq))
    )
    reminders.insert(item, at: 0)
    return item
  }

  func updateReminder(_ item: ReminderItem) async throws -> ReminderItem {
    guard auth.isAuthorized else { throw RemindersBackendError.notAuthorized }
    guard let idx = reminders.firstIndex(where: { $0.id == item.id }) else {
      throw RemindersBackendError.reminderNotFound
    }
    reminders[idx] = item
    return item
  }

  func deleteReminder(id: String) async throws {
    guard auth.isAuthorized else { throw RemindersBackendError.notAuthorized }
    guard let idx = reminders.firstIndex(where: { $0.id == id }) else {
      throw RemindersBackendError.reminderNotFound
    }
    reminders.remove(at: idx)
  }

  func createCalendar(title: String, colorHex: String, sourceIdentifier: String?) async throws -> ReminderCalendarItem {
    guard auth.isAuthorized else { throw RemindersBackendError.notAuthorized }
    let id = "mock-cal-\(nextCalendarSeq)"
    nextCalendarSeq += 1
    let srcTitle = sources.first(where: { $0.id == sourceIdentifier })?.title ?? "iCloud"
    let cal = ReminderCalendarItem(
      id: id,
      title: title,
      colorHex: colorHex,
      sourceTitle: srcTitle,
      sourceIdentifier: sourceIdentifier ?? "src-icloud",
      isDefault: calendars.isEmpty,
      allowsModifications: true
    )
    calendars.append(cal)
    return cal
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
    guard let idx = calendars.firstIndex(where: { $0.id == id }) else {
      throw RemindersBackendError.calendarNotFound
    }
    if calendars[idx].isDefault {
      throw RemindersBackendError.cannotDeleteDefaultCalendar
    }
    calendars.remove(at: idx)
    reminders.removeAll { $0.calendarId == id }
  }

  func startObservingChanges(_ onChange: @escaping @Sendable () -> Void) {
    changeHandler = onChange
  }

  func stopObservingChanges() {
    changeHandler = nil
  }
}

final class RemindersStoreTests: XCTestCase {
  private var suiteName: String!
  private var isolatedDefaults: UserDefaults!

  override func setUp() {
    super.setUp()
    suiteName = "cn.kiliter.qundao.tests.reminders.\(UUID().uuidString)"
    isolatedDefaults = UserDefaults(suiteName: suiteName)!
    isolatedDefaults.removePersistentDomain(forName: suiteName)
  }

  override func tearDown() {
    if let suiteName {
      isolatedDefaults?.removePersistentDomain(forName: suiteName)
    }
    isolatedDefaults = nil
    suiteName = nil
    super.tearDown()
  }

  private func makeFixedDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
    var comps = DateComponents()
    comps.calendar = ReminderItem.gregorianCalendar
    comps.timeZone = ReminderItem.gregorianCalendar.timeZone
    comps.year = year
    comps.month = month
    comps.day = day
    comps.hour = hour
    comps.minute = minute
    comps.second = 0
    return ReminderItem.gregorianCalendar.date(from: comps)!
  }

  @MainActor
  func testSmartViewCountsAndFiltering() async throws {
    let fixedNow = makeFixedDate(2026, 12, 10, 18, 0)
    let todayDay = makeFixedDate(2026, 12, 10)
    let tomorrowDay = makeFixedDate(2026, 12, 11)
    let yesterdayDay = makeFixedDate(2026, 12, 9)

    let backend = MockRemindersBackend()
    backend.calendars = [
      ReminderCalendarItem(id: "cal-work", title: "工作推进", colorHex: "#0B6BCB", sourceTitle: "iCloud", isDefault: true),
    ]
    backend.reminders = [
      ReminderItem(
        id: "r-overdue",
        calendarId: "cal-work",
        title: "补充鉴权流程图",
        notes: "今天上午已逾期",
        dueDate: todayDay,
        hasTime: true,
        dueTimeHour: 10,
        dueTimeMinute: 30,
        priority: .high,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-today-later",
        calendarId: "cal-work",
        title: "晚间发布核对",
        notes: "今晚 21:00",
        dueDate: todayDay,
        hasTime: true,
        dueTimeHour: 21,
        dueTimeMinute: 0,
        priority: .medium,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-tomorrow",
        calendarId: "cal-work",
        title: "周五交付清单",
        dueDate: tomorrowDay,
        hasTime: true,
        dueTimeHour: 15,
        dueTimeMinute: 0,
        priority: .high,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-unscheduled",
        calendarId: "cal-work",
        title: "整理技术债文档",
        dueDate: nil,
        priority: .low,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-done",
        calendarId: "cal-work",
        title: "已完成容灾演练确认",
        dueDate: yesterdayDay,
        priority: .high,
        isCompleted: true
      ),
    ]

    let store = RemindersStore(
      backend: backend,
      defaults: isolatedDefaults,
      nowProvider: { fixedNow }
    )
    await store.refresh()

    XCTAssertEqual(store.smartCounts[.today], 2)
    XCTAssertEqual(store.smartCounts[.overdue], 1)
    XCTAssertEqual(store.smartCounts[.scheduled], 3)
    XCTAssertEqual(store.smartCounts[.highPriority], 2)
    XCTAssertEqual(store.smartCounts[.all], 4)
    XCTAssertEqual(store.smartCounts[.completed], 1)

    // Smart view: Today (includes today + overdue incomplete)
    store.selectSidebar(.smart(.today))
    XCTAssertEqual(Set(store.filteredReminders.map(\.id)), ["r-overdue", "r-today-later"])
    XCTAssertEqual(store.overdueReminders.map(\.id), ["r-overdue"])
    XCTAssertEqual(store.pendingReminders.map(\.id), ["r-today-later"])

    // Smart view: Overdue
    store.selectSidebar(.smart(.overdue))
    XCTAssertEqual(store.filteredReminders.map(\.id), ["r-overdue"])

    // Smart view: High Priority
    store.selectSidebar(.smart(.highPriority))
    XCTAssertEqual(Set(store.filteredReminders.map(\.id)), ["r-overdue", "r-tomorrow"])

    // Smart view: Completed
    store.selectSidebar(.smart(.completed))
    XCTAssertEqual(store.filteredReminders.map(\.id), ["r-done"])
    XCTAssertEqual(store.completedReminders.map(\.id), ["r-done"])

    // Search query filtering in All view
    store.showCompletedInList = false
    store.selectSidebar(.smart(.all))
    store.setSearchQueryImmediately("流程图")
    XCTAssertEqual(store.filteredReminders.map(\.id), ["r-overdue"])
  }

  @MainActor
  func testMultiListWatchedAggregationTogglingSortingAndPruning() async throws {
    let fixedNow = makeFixedDate(2026, 12, 10, 18, 0)
    let todayDay = makeFixedDate(2026, 12, 10)
    let tomorrowDay = makeFixedDate(2026, 12, 11)

    let backend = MockRemindersBackend()
    backend.calendars = [
      ReminderCalendarItem(id: "cal-work", title: "工作推进", colorHex: "#0B6BCB", sourceTitle: "iCloud", isDefault: true),
      ReminderCalendarItem(id: "cal-rel", title: "版本上线", colorHex: "#D97706", sourceTitle: "iCloud"),
      ReminderCalendarItem(id: "cal-life", title: "个人日常", colorHex: "#1D8348", sourceTitle: "我的 Mac"),
      ReminderCalendarItem(id: "cal-mail", title: "邮件待办", colorHex: "#E60012", sourceTitle: "iCloud"),
    ]
    backend.reminders = [
      ReminderItem(
        id: "r-mail-today",
        calendarId: "cal-mail",
        title: "确认 NDA 条款",
        dueDate: todayDay,
        hasTime: true,
        dueTimeHour: 20,
        dueTimeMinute: 30,
        priority: .high,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-work-overdue",
        calendarId: "cal-work",
        title: "补充接口流程图",
        dueDate: todayDay,
        hasTime: true,
        dueTimeHour: 16,
        dueTimeMinute: 0,
        priority: .medium,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-rel-tomorrow",
        calendarId: "cal-rel",
        title: "核对交付清单",
        dueDate: tomorrowDay,
        hasTime: true,
        dueTimeHour: 15,
        dueTimeMinute: 0,
        priority: .medium,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-life-unwatched",
        calendarId: "cal-life",
        title: "买咖啡豆",
        dueDate: tomorrowDay,
        priority: .none,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-mail-completed",
        calendarId: "cal-mail",
        title: "已回复容灾邮件",
        dueDate: todayDay,
        priority: .high,
        isCompleted: true
      ),
    ]

    let store = RemindersStore(
      backend: backend,
      defaults: isolatedDefaults,
      nowProvider: { fixedNow }
    )
    XCTAssertTrue(store.showTodoInCompactNotch)

    await store.refresh()

    // First-time load prefers "邮件待办" + first 2 writable lists ("cal-work", "cal-rel"), excluding 4th ("cal-life")
    XCTAssertEqual(store.watchedCalendarIDs, ["cal-mail", "cal-work", "cal-rel"])
    XCTAssertTrue(isolatedDefaults.bool(forKey: RemindersStore.watchedInitializedKey))

    // Completed item and unwatched "cal-life" item must be excluded; overdue comes first!
    XCTAssertEqual(store.watchedIncompleteCount, 3)
    XCTAssertEqual(
      store.watchedIncompleteReminders.map(\.id),
      ["r-work-overdue", "r-mail-today", "r-rel-tomorrow"]
    )

    // Toggling "cal-life" ON immediately includes its incomplete reminder
    store.toggleWatchedCalendar("cal-life")
    XCTAssertTrue(store.isCalendarWatched("cal-life"))
    XCTAssertEqual(store.watchedIncompleteCount, 4)
    XCTAssertTrue(store.watchedIncompleteReminders.contains(where: { $0.id == "r-life-unwatched" }))

    // Toggling "cal-work" OFF immediately excludes "r-work-overdue"
    store.toggleWatchedCalendar("cal-work")
    XCTAssertFalse(store.isCalendarWatched("cal-work"))
    XCTAssertEqual(store.watchedIncompleteCount, 3)
    XCTAssertFalse(store.watchedIncompleteReminders.contains(where: { $0.id == "r-work-overdue" }))

    // Completing a watched reminder immediately decrements 待(n)
    await store.toggleComplete("r-mail-today")
    XCTAssertEqual(store.watchedIncompleteCount, 2)
    XCTAssertFalse(store.watchedIncompleteReminders.contains(where: { $0.id == "r-mail-today" }))

    // Deleting a watched calendar prunes stale calendar ID cleanly
    await store.deleteCalendar(id: "cal-life")
    XCTAssertFalse(store.watchedCalendarIDs.contains("cal-life"))
    XCTAssertEqual(store.watchedIncompleteCount, 1)
    XCTAssertEqual(store.watchedIncompleteReminders.map(\.id), ["r-rel-tomorrow"])

    // Compact notch toggle persists across reloads
    store.showTodoInCompactNotch = false
    let reloadedStore = RemindersStore(
      backend: backend,
      defaults: isolatedDefaults,
      nowProvider: { fixedNow }
    )
    XCTAssertFalse(reloadedStore.showTodoInCompactNotch)
    XCTAssertEqual(reloadedStore.watchedCalendarIDs, store.watchedCalendarIDs)
  }

  @MainActor
  func testCreateReminderFromMailDualWritesURLSupportsUndoAndInjectedOpenURL() async throws {
    let fixedNow = makeFixedDate(2026, 12, 10, 19, 30)
    let backend = MockRemindersBackend()
    var openedURLs: [URL] = []

    let store = RemindersStore(
      backend: backend,
      defaults: isolatedDefaults,
      urlOpener: { openedURLs.append($0) },
      nowProvider: { fixedNow }
    )

    let mailURL = "message://%3C20261210.194201.budget@corp.example.com%3E"
    let created = try await store.createReminderFromMail(
      title: "核对 2027 Q1 研发云资源预算表并回复周敏",
      summaryDetail: "周五 18:00 前确认表格第 3 页推理集群额度并回复邮件。",
      senderDisplay: "周敏 <zhoumin@corp.example.com>",
      originalSubject: "【需周五前确认】2027 Q1 研发云资源预算核对表",
      messageURLString: mailURL,
      dueDateISO: "2026-12-12",
      dueTimeHHMM: "18:00",
      priorityString: "high",
      targetCalendarID: nil
    )

    // Auto-created "邮件待办" calendar and marked it watched
    XCTAssertEqual(store.calendars.count, 1)
    XCTAssertEqual(store.calendars.first?.title, "邮件待办")
    XCTAssertEqual(store.calendars.first?.colorHex, "#E60012")
    XCTAssertTrue(store.isCalendarWatched(created.calendarId))
    XCTAssertEqual(store.watchedIncompleteCount, 1)

    // Dual-write message:// URL into both urlString and notes
    XCTAssertTrue(created.isMailLink)
    XCTAssertEqual(created.urlString, mailURL)
    XCTAssertTrue(created.notes.contains("【邮件待办总结】周五 18:00 前确认表格第 3 页推理集群额度并回复邮件。"))
    XCTAssertTrue(created.notes.contains("发件人：周敏 <zhoumin@corp.example.com>"))
    XCTAssertTrue(created.notes.contains("原主题：【需周五前确认】2027 Q1 研发云资源预算核对表"))
    XCTAssertTrue(created.notes.contains("原邮件：\(mailURL)"))

    // Parsed ISO date, HH:mm time, priority & high-priority 15-min early reminder
    XCTAssertEqual(created.dueDate, makeFixedDate(2026, 12, 12))
    XCTAssertTrue(created.hasTime)
    XCTAssertEqual(created.dueTimeHour, 18)
    XCTAssertEqual(created.dueTimeMinute, 0)
    XCTAssertEqual(created.priority, .high)
    XCTAssertEqual(created.earlyReminder, .m15)
    XCTAssertEqual(store.hudToast?.message, "已添加到提醒事项")
    XCTAssertTrue(store.canUndo)

    // openURL invokes injected urlOpener with message:// URL without launching Mail.app
    store.openURL(for: created.urlString)
    XCTAssertEqual(openedURLs.map(\.absoluteString), [mailURL])

    // Undo removes the newly created reminder from store and backend
    await store.undoLastAction()
    XCTAssertTrue(store.reminders.isEmpty)
    XCTAssertTrue(backend.reminders.isEmpty)
    XCTAssertEqual(store.watchedIncompleteCount, 0)
  }

  func testUrgentMetadataStoreAndModelHelpers() {
    let urgent = UrgentMetadataStore(defaults: isolatedDefaults)
    XCTAssertFalse(urgent.isUrgent(id: "r1", externalId: "ext-1"))

    urgent.setUrgent(true, id: "r1", externalId: "ext-1")
    XCTAssertTrue(urgent.isUrgent(id: "r1"))
    XCTAssertTrue(urgent.isUrgent(id: "unknown", externalId: "ext-1"))

    let reloaded = UrgentMetadataStore(defaults: isolatedDefaults)
    XCTAssertTrue(reloaded.isUrgent(id: "r1"))

    reloaded.prune(validIDs: ["other"])
    XCTAssertFalse(reloaded.isUrgent(id: "r1", externalId: "ext-1"))

    XCTAssertEqual(ReminderPriority(mailPriorityString: "HIGH"), .high)
    XCTAssertEqual(ReminderPriority(mailPriorityString: "medium"), .medium)
    XCTAssertEqual(ReminderPriority(mailPriorityString: "low"), .low)
    XCTAssertEqual(ReminderPriority(mailPriorityString: "unknown"), .none)

    let parsedTime = FastTimeParser.parse("1830")
    XCTAssertEqual(parsedTime?.hour, 18)
    XCTAssertEqual(parsedTime?.minute, 30)
    XCTAssertNotNil(FastTimeParser.parseISODate("2026-12-12"))
    XCTAssertNil(FastTimeParser.parseISODate("2026-02-30"))
  }

  func testWeChatDeepLinkBuilderRoundTrip() {
    let urlString = WeChatDeepLinkBuilder.buildURLString(
      accountID: "wxid_test+01",
      groupID: "48291048@chatroom",
      recordID: "digest:2026-12-10&batch=1"
    )
    XCTAssertTrue(urlString.hasPrefix("qundao://wechat?"))
    let parsed = WeChatDeepLinkBuilder.parse(urlString)
    XCTAssertEqual(parsed?.accountID, "wxid_test+01")
    XCTAssertEqual(parsed?.groupID, "48291048@chatroom")
    XCTAssertEqual(parsed?.recordID, "digest:2026-12-10&batch=1")

    let item = ReminderItem(id: "r-wx", calendarId: "c1", title: "测试", urlString: urlString)
    XCTAssertTrue(item.isWeChatLink)
    XCTAssertFalse(item.isMailLink)

    XCTAssertNil(WeChatDeepLinkBuilder.parse("https://example.com"))
    XCTAssertNil(WeChatDeepLinkBuilder.parse("message://%3Cabc@corp.com%3E"))
    XCTAssertNil(WeChatDeepLinkBuilder.parse("qundao://wechat?account=wxid&group="))
  }

  @MainActor
  func testCreateReminderFromWeChatIdempotencyReentrancyUndoAndDeepLinkHandler() async throws {
    let fixedNow = makeFixedDate(2026, 12, 10, 20, 15)
    let backend = MockRemindersBackend()
    backend.calendars = [
      ReminderCalendarItem(id: "cal-work", title: "工作推进", colorHex: "#0B6BCB", sourceTitle: "iCloud", isDefault: true),
    ]
    backend.createDelayNanoseconds = 30_000_000 // 30ms to exercise concurrent double-click re-entrancy

    var openedExternalURLs: [URL] = []
    var handledWeChatLinks: [(String, String, String)] = []

    let store = RemindersStore(
      backend: backend,
      defaults: isolatedDefaults,
      urlOpener: { openedExternalURLs.append($0) },
      wechatDeepLinkHandler: { acc, grp, rec in
        handledWeChatLinks.append((acc, grp, rec))
      },
      nowProvider: { fixedNow }
    )
    await store.refresh()

    let recordID = "att-wx-prod-001"
    let evidence = (1...7).map { idx in "成员\(idx)：请补充第 \(idx) 节接口鉴权异常分支说明" }

    // Fire two concurrent calls for the exact same WeChat recordID (simulating rapid double-click)
    async let firstCall = store.createReminderFromWeChat(
      recordID: recordID,
      accountID: "wxid_lingong",
      groupID: "998877@chatroom",
      groupName: "产品研发群",
      preferredTitle: nil,
      summaryText: "明天 10:00 评审签字接口方案，需要你在会前补充鉴权流程图并同步群里。测试同学会一起核对异常分支。",
      reason: "明确提及林工需要在会前补充鉴权流程图",
      evidenceLines: evidence,
      targetCalendarID: nil
    )
    async let secondCall = store.createReminderFromWeChat(
      recordID: recordID,
      accountID: "wxid_lingong",
      groupID: "998877@chatroom",
      groupName: "产品研发群",
      preferredTitle: nil,
      summaryText: "明天 10:00 评审签字接口方案，需要你在会前补充鉴权流程图并同步群里。测试同学会一起核对异常分支。",
      reason: "明确提及林工需要在会前补充鉴权流程图",
      evidenceLines: evidence,
      targetCalendarID: nil
    )

    let (created1, created2) = try await (firstCall, secondCall)
    XCTAssertEqual(created1.id, created2.id)
    XCTAssertEqual(backend.createCallCount, 1, "并发双击只能创建一条 EventKit 提醒")
    XCTAssertFalse(store.isAddingWeChatMemo(recordID))

    // Title derived from first sentence + group prefix
    XCTAssertEqual(created1.title, "【产品研发群】明天 10:00 评审签字接口方案，需要你在会前补充鉴权流程图并同步群里")
    XCTAssertTrue(created1.isWeChatLink)
    XCTAssertEqual(store.hudToast?.message, "已加入备忘提醒")
    XCTAssertEqual(store.watchedIncompleteCount, 1)

    // Structured Chinese notes with max 5 evidence lines & deep link URL
    let expectedURL = WeChatDeepLinkBuilder.buildURLString(
      accountID: "wxid_lingong",
      groupID: "998877@chatroom",
      recordID: recordID
    )
    XCTAssertEqual(created1.urlString, expectedURL)
    XCTAssertTrue(created1.notes.contains("【微信工作备忘】明天 10:00 评审签字接口方案"))
    XCTAssertTrue(created1.notes.contains("来源群聊：产品研发群"))
    XCTAssertTrue(created1.notes.contains("相关依据：明确提及林工需要在会前补充鉴权流程图"))
    XCTAssertTrue(created1.notes.contains("关键原文：\n• 成员1："))
    XCTAssertTrue(created1.notes.contains("• 成员5："))
    XCTAssertFalse(created1.notes.contains("成员6："), "原文证据最多保留 5 条")
    XCTAssertTrue(created1.notes.contains("群岛定位：\(expectedURL)"))

    // Subsequent call is idempotent and returns existing linked reminder immediately
    let linked = store.linkedReminder(forWeChatRecordID: recordID)
    XCTAssertEqual(linked?.id, created1.id)
    let thirdCall = try await store.createReminderFromWeChat(
      recordID: recordID,
      accountID: "wxid_lingong",
      groupID: "998877@chatroom",
      groupName: "产品研发群",
      preferredTitle: "自定义标题",
      summaryText: "摘要",
      reason: "",
      evidenceLines: [],
      targetCalendarID: nil
    )
    XCTAssertEqual(thirdCall.id, created1.id)
    XCTAssertEqual(backend.createCallCount, 1)

    // URL scan fallback works even if UserDefaults dictionary is cleared
    isolatedDefaults.removeObject(forKey: RemindersStore.wechatLinksKey)
    let reloadedStore = RemindersStore(
      backend: backend,
      defaults: isolatedDefaults,
      nowProvider: { fixedNow }
    )
    await reloadedStore.refresh()
    XCTAssertEqual(reloadedStore.linkedReminder(forWeChatRecordID: recordID)?.id, created1.id)

    // openURL invokes wechatDeepLinkHandler directly without launching external URL opener
    store.openURL(for: created1.urlString)
    XCTAssertEqual(handledWeChatLinks.count, 1)
    XCTAssertEqual(handledWeChatLinks.first?.0, "wxid_lingong")
    XCTAssertEqual(handledWeChatLinks.first?.1, "998877@chatroom")
    XCTAssertEqual(handledWeChatLinks.first?.2, recordID)
    XCTAssertTrue(openedExternalURLs.isEmpty)

    // Fallback to urlOpener when wechatDeepLinkHandler is nil
    store.wechatDeepLinkHandler = nil
    store.openURL(for: created1.urlString)
    XCTAssertEqual(openedExternalURLs.map(\.absoluteString), [expectedURL])

    // Undo deletes the reminder and clears linkage
    await store.undoLastAction()
    XCTAssertNil(store.linkedReminder(forWeChatRecordID: recordID))
    XCTAssertTrue(store.reminders.isEmpty)
    XCTAssertEqual(store.watchedIncompleteCount, 0)
    let persistedLinks = isolatedDefaults.dictionary(forKey: RemindersStore.wechatLinksKey) as? [String: String] ?? [:]
    XCTAssertNil(persistedLinks[recordID])
  }

  @MainActor
  func testResponsiveColumnMetricsAndHostingBoundsWithLargeCompletedHistory() async throws {
    let wide = RemindersColumnMetrics.compute(pageWidth: 1040, sidebarCollapsed: false, inspectorOpen: true)
    XCTAssertEqual(wide.sidebarWidth, 212)
    XCTAssertEqual(wide.inspectorWidth, 300)
    XCTAssertFalse(wide.useOverlayInspector)
    XCTAssertGreaterThanOrEqual(wide.centerWidth, 360)

    let medium = RemindersColumnMetrics.compute(pageWidth: 880, sidebarCollapsed: false, inspectorOpen: true)
    XCTAssertEqual(medium.sidebarWidth, 188)
    XCTAssertEqual(medium.inspectorWidth, 268)
    XCTAssertFalse(medium.useOverlayInspector)
    XCTAssertGreaterThanOrEqual(medium.centerWidth, 360)

    let compact = RemindersColumnMetrics.compute(pageWidth: 760, sidebarCollapsed: false, inspectorOpen: true)
    XCTAssertEqual(compact.sidebarWidth, 188)
    XCTAssertTrue(compact.useOverlayInspector, "紧凑宽度下双边栏同时开启时检查器必须切换为右抽屉以保障中栏 >= 360pt")
    XCTAssertEqual(compact.inspectorWidth, 276)
    XCTAssertGreaterThanOrEqual(compact.centerWidth, 360)

    let fixedNow = makeFixedDate(2026, 12, 10, 18, 0)
    let backend = MockRemindersBackend()
    backend.calendars = [
      ReminderCalendarItem(id: "cal-1", title: "工作推进", colorHex: "#E60012", sourceTitle: "iCloud", isDefault: true),
    ]
    var items: [ReminderItem] = [
      ReminderItem(
        id: "r-active-1",
        calendarId: "cal-1",
        title: "待跟进发布验证",
        notes: "备注说明",
        urlString: "message://%3Ctest@corp.example.com%3E",
        dueDate: makeFixedDate(2026, 12, 10),
        hasTime: true,
        dueTimeHour: 19,
        dueTimeMinute: 30,
        isUrgent: true,
        recurrence: .weekly,
        earlyReminder: .m15,
        priority: .high,
        isCompleted: false
      )
    ]
    for idx in 1...150 {
      items.append(
        ReminderItem(
          id: "r-done-\(idx)",
          calendarId: "cal-1",
          title: "历史已完成事项 #\(idx)",
          isCompleted: true
        )
      )
    }
    backend.reminders = items

    let store = RemindersStore(backend: backend, defaults: isolatedDefaults, nowProvider: { fixedNow })
    XCTAssertTrue(store.completedSectionCollapsed, "已完成分区默认应折叠，避免首屏挂载大量历史卡片")
    await store.refresh()

    for testWidth: CGFloat in [740, 860, 1040] {
      let host = NSHostingView(rootView: RemindersManagementPage(store: store))
      host.sizingOptions = []
      host.frame = NSRect(x: 0, y: 0, width: testWidth, height: 620)
      host.layoutSubtreeIfNeeded()
      XCTAssertEqual(host.bounds.width, testWidth, accuracy: 0.5)
    }
  }

  @MainActor
  func testForegroundRefreshThrottleAndQuietBackgroundSync() async throws {
    var currentNow = makeFixedDate(2026, 12, 10, 18, 0)
    let backend = MockRemindersBackend()
    backend.calendars = [
      ReminderCalendarItem(id: "cal-1", title: "工作推进", colorHex: "#0B6BCB", sourceTitle: "iCloud", isDefault: true),
    ]
    backend.reminders = [
      ReminderItem(id: "r-1", calendarId: "cal-1", title: "测试事项", isCompleted: false),
    ]

    let store = RemindersStore(
      backend: backend,
      defaults: isolatedDefaults,
      nowProvider: { currentNow }
    )

    // Initial cold load fetches once
    await store.refreshIncompleteBadgeIfAuthorized()
    XCTAssertEqual(backend.fetchCallCount, 1)
    let initialSyncText = store.lastSyncText

    // Foreground re-activation within 8 seconds is throttled (0 redundant EventKit queries)
    currentNow = currentNow.addingTimeInterval(3.0)
    await store.refreshIncompleteBadgeIfAuthorized()
    XCTAssertEqual(backend.fetchCallCount, 1)

    // After 8+ seconds, silent background check runs without mutating lastSyncText when data is unchanged
    currentNow = currentNow.addingTimeInterval(75.0)
    await store.refreshIncompleteBadgeIfAuthorized()
    XCTAssertEqual(backend.fetchCallCount, 2)
    XCTAssertFalse(store.isSyncing)
    XCTAssertEqual(store.lastSyncText, initialSyncText, "无数据变更的静默后台检查不应无意义刷新同步时间戳")
  }

  func testReminderDuePresetResolveAcrossWeekdaysAndTimes() {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone.current

    XCTAssertEqual(ReminderDuePreset.quickAddPresets, [.today, .today18, .tomorrow09, .friday18])
    XCTAssertEqual(ReminderDuePreset.today.displayName, "今天")
    XCTAssertEqual(ReminderDuePreset.today.shortBadge, "今天 [默认]")

    // 2026-12-10 is Thursday
    let thursdayAfternoon = makeFixedDate(2026, 12, 10, 14, 20)
    let thursdayDay = makeFixedDate(2026, 12, 10)

    let todayResolved = ReminderDuePreset.today.resolve(now: thursdayAfternoon, calendar: cal)
    XCTAssertEqual(todayResolved.dueDate, thursdayDay)
    XCTAssertFalse(todayResolved.hasTime)
    XCTAssertEqual(todayResolved.hour, 9)
    XCTAssertEqual(todayResolved.minute, 0)
    XCTAssertTrue(
      ReminderDuePreset.today.matches(
        dueDate: todayResolved.dueDate,
        hasTime: todayResolved.hasTime,
        hour: todayResolved.hour,
        minute: todayResolved.minute,
        now: thursdayAfternoon,
        calendar: cal
      )
    )

    let today18Resolved = ReminderDuePreset.today18.resolve(now: thursdayAfternoon, calendar: cal)
    XCTAssertEqual(today18Resolved.dueDate, thursdayDay)
    XCTAssertTrue(today18Resolved.hasTime)
    XCTAssertEqual(today18Resolved.hour, 18)
    XCTAssertEqual(today18Resolved.minute, 0)

    let tomorrow09Resolved = ReminderDuePreset.tomorrow09.resolve(now: thursdayAfternoon, calendar: cal)
    XCTAssertEqual(tomorrow09Resolved.dueDate, makeFixedDate(2026, 12, 11))
    XCTAssertTrue(tomorrow09Resolved.hasTime)
    XCTAssertEqual(tomorrow09Resolved.hour, 9)
    XCTAssertEqual(tomorrow09Resolved.minute, 0)

    let friFromThu = ReminderDuePreset.friday18.resolve(now: thursdayAfternoon, calendar: cal)
    XCTAssertEqual(friFromThu.dueDate, makeFixedDate(2026, 12, 11))
    XCTAssertTrue(friFromThu.hasTime)
    XCTAssertEqual(friFromThu.hour, 18)
    XCTAssertEqual(friFromThu.minute, 0)

    // Friday before 18:00 -> same Friday 18:00
    let fridayAfternoon = makeFixedDate(2026, 12, 11, 15, 0)
    let friBefore18 = ReminderDuePreset.friday18.resolve(now: fridayAfternoon, calendar: cal)
    XCTAssertEqual(friBefore18.dueDate, makeFixedDate(2026, 12, 11))
    XCTAssertEqual(friBefore18.hour, 18)

    // Friday after 18:00 -> next Friday 18:00 (+7 days)
    let fridayNight = makeFixedDate(2026, 12, 11, 19, 30)
    let friAfter18 = ReminderDuePreset.friday18.resolve(now: fridayNight, calendar: cal)
    XCTAssertEqual(friAfter18.dueDate, makeFixedDate(2026, 12, 18))
    XCTAssertEqual(friAfter18.hour, 18)

    // Next Monday 09:00 from Thursday -> 2026-12-14; from Monday -> 2026-12-21
    let monFromThu = ReminderDuePreset.nextMonday09.resolve(now: thursdayAfternoon, calendar: cal)
    XCTAssertEqual(monFromThu.dueDate, makeFixedDate(2026, 12, 14))
    XCTAssertTrue(monFromThu.hasTime)
    XCTAssertEqual(monFromThu.hour, 9)
    XCTAssertEqual(monFromThu.minute, 0)

    let mondayMorning = makeFixedDate(2026, 12, 14, 8, 30)
    let monFromMon = ReminderDuePreset.nextMonday09.resolve(now: mondayMorning, calendar: cal)
    XCTAssertEqual(monFromMon.dueDate, makeFixedDate(2026, 12, 21))

    let noDateResolved = ReminderDuePreset.noDate.resolve(now: thursdayAfternoon, calendar: cal)
    XCTAssertNil(noDateResolved.dueDate)
    XCTAssertFalse(noDateResolved.hasTime)
  }

  @MainActor
  func testWatchedTodayVsUpcomingPartitioningDefaultTodayBridgesAndLiveLookup() async throws {
    let fixedNow = makeFixedDate(2026, 12, 10, 14, 0)
    let yesterdayDay = makeFixedDate(2026, 12, 9)
    let todayDay = makeFixedDate(2026, 12, 10)
    let tomorrowDay = makeFixedDate(2026, 12, 11)

    let backend = MockRemindersBackend()
    backend.calendars = [
      ReminderCalendarItem(id: "cal-mail", title: "邮件待办", colorHex: "#E60012", sourceTitle: "iCloud", isDefault: true),
      ReminderCalendarItem(id: "cal-work", title: "工作推进", colorHex: "#0B6BCB", sourceTitle: "iCloud"),
      ReminderCalendarItem(id: "cal-private", title: "私人清单", colorHex: "#4B5563", sourceTitle: "我的 Mac"),
    ]
    backend.reminders = [
      ReminderItem(
        id: "r-overdue",
        externalId: "ext-overdue",
        calendarId: "cal-work",
        title: "补签架构评审纪要",
        dueDate: yesterdayDay,
        hasTime: true,
        dueTimeHour: 17,
        dueTimeMinute: 0,
        priority: .high,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-today",
        externalId: "ext-today",
        calendarId: "cal-mail",
        title: "今日确认预算表",
        dueDate: todayDay,
        hasTime: true,
        dueTimeHour: 18,
        dueTimeMinute: 0,
        priority: .medium,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-tomorrow",
        externalId: "ext-tomorrow",
        calendarId: "cal-work",
        title: "明日晨会汇报",
        dueDate: tomorrowDay,
        hasTime: true,
        dueTimeHour: 9,
        dueTimeMinute: 30,
        priority: .low,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-undated",
        externalId: "ext-undated",
        calendarId: "cal-mail",
        title: "整理季度技术复盘提纲",
        dueDate: nil,
        isCompleted: false
      ),
      ReminderItem(
        id: "r-done",
        externalId: "ext-done",
        calendarId: "cal-mail",
        title: "已完成事项",
        dueDate: todayDay,
        isCompleted: true
      ),
    ]

    let store = RemindersStore(
      backend: backend,
      defaults: isolatedDefaults,
      nowProvider: { fixedNow }
    )
    XCTAssertFalse(store.hasLoadedRemindersAtLeastOnce)
    // Quick capture defaults to today
    XCTAssertEqual(store.quickDueDate, todayDay)
    XCTAssertFalse(store.quickHasTime)

    var catalogChangeCallCount = 0
    store.onRemindersCatalogOrItemsChanged = {
      catalogChangeCallCount += 1
    }

    await store.refresh()
    XCTAssertTrue(store.hasLoadedRemindersAtLeastOnce)
    XCTAssertGreaterThanOrEqual(catalogChangeCallCount, 1)

    // Make cal-private unwatched explicitly to verify watched-only partitioning
    if store.isCalendarWatched("cal-private") {
      store.toggleWatchedCalendar("cal-private")
    }

    // 今 N = overdue (1) + due today (1) = 2; 后续 = tomorrow (1) + undated (1) = 2; 待 M = 4
    XCTAssertEqual(store.watchedOverdueCount, 1)
    XCTAssertEqual(store.watchedTodayCount, 2)
    XCTAssertEqual(store.watchedTodayReminders.map(\.id), ["r-overdue", "r-today"])
    XCTAssertEqual(store.watchedUpcomingReminders.map(\.id), ["r-tomorrow", "r-undated"])
    XCTAssertEqual(store.watchedIncompleteCount, 4)

    // Mail bridge without dueDateISO defaults to TODAY (.today)
    let mailDefaultToday = try await store.createReminderFromMail(
      title: "回复法务合同审批",
      summaryDetail: "确认补充条款无误后回信",
      senderDisplay: "法务部 <legal@corp.example.com>",
      originalSubject: "合同审批确认",
      messageURLString: "message://%3Clegal-001@corp.example.com%3E",
      dueDateISO: nil,
      dueTimeHHMM: nil,
      priorityString: "medium",
      targetCalendarID: "cal-mail"
    )
    XCTAssertEqual(mailDefaultToday.dueDate, todayDay)
    XCTAssertFalse(mailDefaultToday.hasTime)
    XCTAssertEqual(store.watchedTodayCount, 3)
    XCTAssertEqual(store.watchedIncompleteCount, 5)

    // Mail bridge with explicit .tomorrow09 preset lands in upcoming bucket
    let mailTomorrow = try await store.createReminderFromMail(
      title: "准备明早周会材料",
      summaryDetail: "明早 09:00 前发群里",
      senderDisplay: "PMO <pmo@corp.example.com>",
      originalSubject: "周会材料收集",
      messageURLString: "message://%3Cpmo-002@corp.example.com%3E",
      dueDateISO: "2026-12-10",
      dueTimeHHMM: "12:00",
      priorityString: "low",
      targetCalendarID: "cal-mail",
      duePreset: .tomorrow09
    )
    XCTAssertEqual(mailTomorrow.dueDate, tomorrowDay)
    XCTAssertTrue(mailTomorrow.hasTime)
    XCTAssertEqual(mailTomorrow.dueTimeHour, 9)
    XCTAssertEqual(store.watchedTodayCount, 3)
    XCTAssertEqual(store.watchedUpcomingReminders.count, 3)
    XCTAssertEqual(store.watchedIncompleteCount, 6)

    // WeChat bridge defaults to TODAY (.today)
    let wxDefaultToday = try await store.createReminderFromWeChat(
      recordID: "wx-v2-today-1",
      accountID: "wxid_user",
      groupID: "12345@chatroom",
      groupName: "核心架构群",
      preferredTitle: "跟进网关限流压测报告",
      summaryText: "今天下班前同步网关限流压测数据。",
      reason: "@你 跟进压测结果",
      evidenceLines: ["张工：@林工 今天同步一下网关限流压测数据"],
      targetCalendarID: "cal-work"
    )
    XCTAssertEqual(wxDefaultToday.dueDate, todayDay)
    XCTAssertFalse(wxDefaultToday.hasTime)
    XCTAssertEqual(store.watchedTodayCount, 4)
    XCTAssertEqual(store.watchedIncompleteCount, 7)

    // Context-menu quick helpers: applyDuePreset, setPriority, moveReminder
    await store.applyDuePreset(.noDate, to: wxDefaultToday.id)
    XCTAssertNil(store.reminder(for: wxDefaultToday.id)?.dueDate)
    XCTAssertEqual(store.watchedTodayCount, 3)
    XCTAssertEqual(store.watchedIncompleteCount, 7)

    await store.setPriority(.high, for: wxDefaultToday.id)
    XCTAssertEqual(store.reminder(for: wxDefaultToday.id)?.priority, .high)

    await store.moveReminder(wxDefaultToday.id, toCalendar: "cal-private")
    XCTAssertEqual(store.reminder(for: wxDefaultToday.id)?.calendarId, "cal-private")
    XCTAssertEqual(store.watchedIncompleteCount, 6, "移入未纳入监控的列表后应立即从 待 M 移出")

    // liveReminder matches by BOTH id and externalId (including completed items)
    XCTAssertEqual(store.liveReminder(matchingIDOrExternalID: mailDefaultToday.id)?.id, mailDefaultToday.id)
    XCTAssertEqual(store.liveReminder(matchingIDOrExternalID: mailDefaultToday.externalId)?.id, mailDefaultToday.id)
    XCTAssertEqual(store.liveReminder(matchingIDOrExternalID: "ext-done")?.id, "r-done")
    XCTAssertNil(store.liveReminder(matchingIDOrExternalID: "non-existent-id"))

    // deleteReminderIfPresent supports matching by externalId and triggers onRemindersCatalogOrItemsChanged
    let beforeDeleteCallbacks = catalogChangeCallCount
    await store.deleteReminderIfPresent(matchingIDOrExternalID: mailDefaultToday.externalId)
    XCTAssertNil(store.liveReminder(matchingIDOrExternalID: mailDefaultToday.id))
    XCTAssertNil(store.liveReminder(matchingIDOrExternalID: mailDefaultToday.externalId))
    XCTAssertGreaterThan(catalogChangeCallCount, beforeDeleteCallbacks)
    XCTAssertEqual(store.watchedTodayCount, 2)
    XCTAssertEqual(store.watchedIncompleteCount, 5)
  }
}
