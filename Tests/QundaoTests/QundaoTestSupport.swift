import Foundation
import QundaoCore
import XCTest
@testable import Qundao

// MARK: - 1. 线程安全共享 URLProtocol 测试桩

final class AppTestURLProtocol: URLProtocol {
  typealias SyncHandler = (URLRequest) throws -> (HTTPURLResponse, Data)
  typealias AsyncHandler = (URLRequest, @escaping (Result<(HTTPURLResponse, Data), Error>) -> Void) -> Void

  private static let lock = NSLock()
  private static var _recordedRequests: [URLRequest] = []
  private static var _handler: SyncHandler?
  private static var _asyncHandler: AsyncHandler?

  private var finished = false
  private let instanceLock = NSLock()

  static var recordedRequests: [URLRequest] {
    lock.withLock { _recordedRequests }
  }

  static var requestCount: Int {
    lock.withLock { _recordedRequests.count }
  }

  static var handler: SyncHandler? {
    get { lock.withLock { _handler } }
    set {
      lock.withLock {
        _handler = newValue
        if newValue != nil { _asyncHandler = nil }
      }
    }
  }

  static var asyncHandler: AsyncHandler? {
    get { lock.withLock { _asyncHandler } }
    set {
      lock.withLock {
        _asyncHandler = newValue
        if newValue != nil { _handler = nil }
      }
    }
  }

  /// 便捷配置：按请求体 UTF-8 字符串返回 200 JSON `Data`（如 `MailStoreTests` 模拟 Responses API）。
  static func setBodyStringResponder(_ responder: @escaping (String) throws -> Data) {
    handler = { request in
      let bodyString = try extractBodyString(from: request)
      let payload = try responder(bodyString)
      let url = request.url ?? URL(string: "https://api.openai.com/v1/responses")!
      guard let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
      ) else {
        throw URLError(.badServerResponse)
      }
      return (response, payload)
    }
  }

  static func pureSummaryResponseJSON(
    summary: String,
    todos: [[String: Any]]
  ) throws -> Data {
    let innerObj: [String: Any] = [
      "summary": summary,
      "hasTodo": !todos.isEmpty,
      "todos": todos,
    ]
    let innerData = try JSONSerialization.data(withJSONObject: innerObj)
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
    return try JSONSerialization.data(withJSONObject: envelope)
  }

  static func extractBodyData(from request: URLRequest) throws -> Data {
    if let data = request.httpBody {
      return data
    }
    guard let stream = request.httpBodyStream else {
      return Data()
    }
    stream.open()
    defer { stream.close() }
    var buffer = [UInt8](repeating: 0, count: 4_096)
    var data = Data()
    while true {
      let read = stream.read(&buffer, maxLength: buffer.count)
      if read < 0 {
        throw stream.streamError ?? AppFailure.message("读取测试请求 httpBodyStream 失败")
      }
      if read == 0 {
        break
      }
      data.append(buffer, count: read)
    }
    return data
  }

  static func extractBodyString(from request: URLRequest) throws -> String {
    String(decoding: try extractBodyData(from: request), as: UTF8.self)
  }

  static func makeSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AppTestURLProtocol.self]
    return URLSession(configuration: config)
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
    let (syncHandler, asyncHandler) = Self.lock.withLock { () -> (SyncHandler?, AsyncHandler?) in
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

// MARK: - 2. 线程安全共享 MailSourceProtocol Mock

final class TestMockMailSource: MailSourceProtocol, @unchecked Sendable {
  private let lock = NSLock()
  private var _isRunning: Bool
  private var _accounts: [String]
  private var _accountFetchErrorMessage: String?
  private var _simulateLaunchStartsMail: Bool
  private var _headers: [MailHeaderItem] = []
  private var _bodies: [String: String] = [:]
  private var _contentFetchDelayNanoseconds: UInt64 = 0
  private var _onFetchContentStarted: (@Sendable (String) -> Void)?
  private var _fetchHeadersCallCount: Int = 0
  private var _fetchContentCallCount: Int = 0
  private var _launchCallCount: Int = 0

  init(
    isRunning: Bool = true,
    simulateLaunchStartsMail: Bool = true,
    accounts: [String] = ["工作邮箱 (iCloud)", "企业邮箱 (Exchange)"]
  ) {
    self._isRunning = isRunning
    self._simulateLaunchStartsMail = simulateLaunchStartsMail
    self._accounts = accounts
  }

  var isRunning: Bool {
    get { lock.withLock { _isRunning } }
    set { lock.withLock { _isRunning = newValue } }
  }

  /// 兼容旧测试字段别名 `running`。
  var running: Bool {
    get { isRunning }
    set { isRunning = newValue }
  }

  var accounts: [String] {
    get { lock.withLock { _accounts } }
    set { lock.withLock { _accounts = newValue } }
  }

  var accountFetchErrorMessage: String? {
    get { lock.withLock { _accountFetchErrorMessage } }
    set { lock.withLock { _accountFetchErrorMessage = newValue } }
  }

  var simulateLaunchStartsMail: Bool {
    get { lock.withLock { _simulateLaunchStartsMail } }
    set { lock.withLock { _simulateLaunchStartsMail = newValue } }
  }

  var headers: [MailHeaderItem] {
    get { lock.withLock { _headers } }
    set { lock.withLock { _headers = newValue } }
  }

  var bodies: [String: String] {
    get { lock.withLock { _bodies } }
    set { lock.withLock { _bodies = newValue } }
  }

  var contentFetchDelayNanoseconds: UInt64 {
    get { lock.withLock { _contentFetchDelayNanoseconds } }
    set { lock.withLock { _contentFetchDelayNanoseconds = newValue } }
  }

  var onFetchContentStarted: (@Sendable (String) -> Void)? {
    get { lock.withLock { _onFetchContentStarted } }
    set { lock.withLock { _onFetchContentStarted = newValue } }
  }

  var fetchHeadersCallCount: Int { lock.withLock { _fetchHeadersCallCount } }
  var fetchContentCallCount: Int { lock.withLock { _fetchContentCallCount } }
  var launchCallCount: Int { lock.withLock { _launchCallCount } }

  func isMailAppRunning() -> Bool {
    isRunning
  }

  func launchMailApp() async -> Bool {
    lock.withLock {
      _launchCallCount += 1
      if _simulateLaunchStartsMail {
        _isRunning = true
      }
      return _isRunning
    }
  }

  func fetchAccountNames() async throws -> [String] {
    try lock.withLock {
      if let err = _accountFetchErrorMessage {
        throw AppFailure.message(err)
      }
      return _accounts
    }
  }

  func fetchRecentHeaders(
    since cutoffDate: Date,
    maxCount: Int,
    accountFilter: Set<String>
  ) async throws -> [MailHeaderItem] {
    lock.withLock {
      _fetchHeadersCallCount += 1
      let filtered = _headers.filter { item in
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
    let (delay, text, callback): (UInt64, String, (@Sendable (String) -> Void)?) = lock.withLock {
      _fetchContentCallCount += 1
      let normalized = MailURLBuilder.normalizeMessageID(messageID)
      let body = _bodies[messageID] ?? _bodies[normalized] ?? "合成邮件正文：\(normalized)"
      return (_contentFetchDelayNanoseconds, body, _onFetchContentStarted)
    }
    callback?(messageID)
    if delay > 0 {
      try await Task.sleep(nanoseconds: delay)
    }
    return text
  }
}

// MARK: - 3. 统一共享 RemindersBackendProtocol Mock

final class TestMockRemindersBackend: RemindersBackendProtocol, @unchecked Sendable {
  var auth: RemindersAuthState
  var nextGrantedAuth: RemindersAuthState = .fullAccess
  var sources: [ReminderSourceInfo] = [
    ReminderSourceInfo(id: "src-icloud", title: "iCloud"),
    ReminderSourceInfo(id: "src-local", title: "我的 Mac"),
  ]
  var calendars: [ReminderCalendarItem]
  var reminders: [ReminderItem] = []
  /// 按创建先后顺序记录（供断言 `createdReminders.first` / `.last` 的测试使用）。
  private(set) var createdReminders: [ReminderItem] = []
  var createDelayNanoseconds: UInt64 = 0
  private(set) var requestAccessCount = 0
  private(set) var createCallCount = 0
  private(set) var fetchCallCount = 0
  private var nextReminderSeq = 1
  private var nextCalendarSeq = 1
  private var changeHandler: (@Sendable () -> Void)?

  init(
    auth: RemindersAuthState = .fullAccess,
    calendars: [ReminderCalendarItem] = []
  ) {
    self.auth = auth
    self.calendars = calendars
  }

  static func withDefaultMailCalendar(
    id: String = "cal-mail",
    title: String = "邮件待办",
    auth: RemindersAuthState = .fullAccess
  ) -> TestMockRemindersBackend {
    TestMockRemindersBackend(
      auth: auth,
      calendars: [
        ReminderCalendarItem(
          id: id,
          title: title,
          colorHex: "#E60012",
          sourceTitle: "iCloud",
          sourceIdentifier: "src-icloud",
          isDefault: true,
          allowsModifications: true
        )
      ]
    )
  }

  func authorizationStatus() -> RemindersAuthState {
    auth
  }

  func requestFullAccess() async throws -> RemindersAuthState {
    requestAccessCount += 1
    auth = nextGrantedAuth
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
      try await Task.sleep(nanoseconds: createDelayNanoseconds)
    }
    let id = "mock-rem-\(nextReminderSeq)"
    nextReminderSeq += 1
    let timestamp = Date(timeIntervalSince1970: 1_700_000_000 + Double(nextReminderSeq))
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
      creationDate: timestamp,
      lastModifiedDate: timestamp
    )
    reminders.insert(item, at: 0)
    createdReminders.append(item)
    return item
  }

  func updateReminder(_ item: ReminderItem) async throws -> ReminderItem {
    guard auth.isAuthorized else { throw RemindersBackendError.notAuthorized }
    guard let idx = reminders.firstIndex(where: { $0.id == item.id }) else {
      throw RemindersBackendError.reminderNotFound
    }
    reminders[idx] = item
    if let cIdx = createdReminders.firstIndex(where: { $0.id == item.id }) {
      createdReminders[cIdx] = item
    }
    return item
  }

  func deleteReminder(id: String) async throws {
    guard auth.isAuthorized else { throw RemindersBackendError.notAuthorized }
    guard let idx = reminders.firstIndex(where: { $0.id == id }) else {
      throw RemindersBackendError.reminderNotFound
    }
    reminders.remove(at: idx)
    createdReminders.removeAll { $0.id == id }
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
    guard auth.isAuthorized else { throw RemindersBackendError.notAuthorized }
    guard let idx = calendars.firstIndex(where: { $0.id == id }) else {
      throw RemindersBackendError.calendarNotFound
    }
    calendars[idx].title = title
    calendars[idx].colorHex = colorHex
    return calendars[idx]
  }

  func deleteCalendar(id: String) async throws {
    guard auth.isAuthorized else { throw RemindersBackendError.notAuthorized }
    guard let idx = calendars.firstIndex(where: { $0.id == id }) else {
      throw RemindersBackendError.calendarNotFound
    }
    if calendars[idx].isDefault {
      throw RemindersBackendError.cannotDeleteDefaultCalendar
    }
    calendars.remove(at: idx)
    reminders.removeAll { $0.calendarId == id }
    createdReminders.removeAll { $0.calendarId == id }
  }

  func startObservingChanges(_ onChange: @escaping @Sendable () -> Void) {
    changeHandler = onChange
  }

  func stopObservingChanges() {
    changeHandler = nil
  }

  func emitExternalChangeNotification() {
    changeHandler?()
  }
}

// MARK: - 4. 完全隔离宿主环境的 AppStore 测试夹具

@MainActor
final class IsolatedAppStoreHarness {
  let root: URL
  let suiteName: String
  let defaults: UserDefaults
  let urlSession: URLSession
  let mailSource: TestMockMailSource
  let remindersBackend: TestMockRemindersBackend
  let remindersStore: RemindersStore
  let store: AppStore
  private var cleanedUp = false

  init(
    prefix: String = "qundao-isolated",
    blockConfig: Bool = false,
    corruptDatabase: Bool = false,
    mailRunning: Bool = false,
    remindersAuth: RemindersAuthState = .fullAccess,
    urlSession: URLSession? = nil,
    configureDefaults: ((UserDefaults) -> Void)? = nil
  ) throws {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    self.root = root

    let suiteName = "cn.kiliter.qundao.tests.\(UUID().uuidString)"
    guard let defaults = UserDefaults(suiteName: suiteName) else {
      throw AppFailure.message("无法创建测试隔离 UserDefaults suite")
    }
    defaults.removePersistentDomain(forName: suiteName)
    configureDefaults?(defaults)
    self.suiteName = suiteName
    self.defaults = defaults

    let stateDir = root.appendingPathComponent("state", isDirectory: true)
    if corruptDatabase {
      try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
      let dbURL = stateDir.appendingPathComponent(SnapshotPersistence.databaseName)
      try Data("corrupted-not-a-sqlite-database".utf8).write(to: dbURL)
    }

    let configDir = root.appendingPathComponent("config", isDirectory: true)
    if blockConfig {
      try Data("合成不可写父路径".utf8).write(to: configDir)
    }

    let resolvedSession = urlSession ?? AppTestURLProtocol.makeSession()
    self.urlSession = resolvedSession

    let mailSource = TestMockMailSource(isRunning: mailRunning)
    self.mailSource = mailSource

    let remindersBackend = TestMockRemindersBackend.withDefaultMailCalendar(auth: remindersAuth)
    self.remindersBackend = remindersBackend

    let remindersStore = RemindersStore(backend: remindersBackend, defaults: defaults)
    self.remindersStore = remindersStore

    self.store = AppStore(
      disk: DiskStore(directory: stateDir),
      configFile: AppConfigFile(url: configDir.appendingPathComponent("config.toml")),
      log: EventLog(directory: root.appendingPathComponent("logs", isDirectory: true)),
      urlSession: resolvedSession,
      remindersStore: remindersStore,
      mailSource: mailSource,
      userDefaults: defaults
    )
  }

  func cleanup(saveState: Bool = true) {
    guard !cleanedUp else { return }
    cleanedUp = true
    store.running = false
    store.stop()
    store.stopGroupStateRefresh()
    if saveState && store.persistenceHealthy {
      store.saveNow()
    }
    store.log.flush()
    defaults.removePersistentDomain(forName: suiteName)
    try? FileManager.default.removeItem(at: root)
  }
}

@MainActor
func waitUntilTestCondition(
  timeoutIterations: Int = 200,
  stepNanoseconds: UInt64 = 5_000_000,
  message: String = "等待异步状态条件超时",
  file: StaticString = #filePath,
  line: UInt = #line,
  _ condition: () -> Bool
) async {
  for _ in 0..<timeoutIterations {
    if condition() { return }
    try? await Task.sleep(nanoseconds: stepNanoseconds)
  }
  XCTFail(message, file: file, line: line)
}
