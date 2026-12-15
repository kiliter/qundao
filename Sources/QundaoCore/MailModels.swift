import Foundation

/// 邮件在应用内的唯一三态生命周期：暂不处理 / 已添加待办事项 / 已忽略。
public enum MailLifecycleState: String, Codable, Equatable, CaseIterable, Sendable {
  case deferred = "deferred"
  case added = "added"
  case ignored = "ignored"

  public var displayName: String {
    switch self {
    case .deferred: return "暂不处理"
    case .added: return "已添加待办事项"
    case .ignored: return "已忽略"
    }
  }
}

/// 兼容旧版 SQLite JSON 记录的状态枚举；新逻辑统一使用 `MailLifecycleState` + `dismissedFromNotch`。
public enum MailNotchStatus: String, Codable, Equatable, CaseIterable, Sendable {
  case inNotch = "in_notch"
  case deferred = "deferred"
  case added = "added"
  case ignored = "ignored"
}

/// 历史分类常量仅保留编译兼容；V2 起不再对邮件做分类打标。
public enum MailCategory {
  public static let needAction = "需要处理"
  public static let needReply = "待回复"
  public static let workNotice = "工作通知"
  public static let schedule = "日程会议"
  public static let billing = "账单报销"
  public static let promotion = "订阅推广"

  public static let defaults: [String] = [
    needAction,
    needReply,
    workNotice,
    schedule,
    billing,
    promotion,
  ]

  public static func normalize(_ raw: String) -> String {
    raw.trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

public struct MailExtractedTodo: Identifiable, Codable, Equatable, Sendable {
  public var id: String
  public var title: String
  public var detail: String
  public var dueDateISO: String?
  public var dueTimeHHMM: String?
  public var priority: String
  public var targetCalendarID: String?
  public var addedReminderID: String?

  public init(
    id: String = UUID().uuidString,
    title: String,
    detail: String,
    dueDateISO: String? = nil,
    dueTimeHHMM: String? = nil,
    priority: String = "medium",
    targetCalendarID: String? = nil,
    addedReminderID: String? = nil
  ) {
    self.id = id
    self.title = title
    self.detail = detail
    self.dueDateISO = dueDateISO
    self.dueTimeHHMM = dueTimeHHMM
    self.priority = priority
    self.targetCalendarID = targetCalendarID
    self.addedReminderID = addedReminderID
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case title
    case detail
    case dueDateISO
    case dueTimeHHMM
    case priority
    case targetCalendarID
    case addedReminderID
  }

  private enum FallbackKeys: String, CodingKey {
    case dueDate = "due_date"
    case dueDateISO = "due_date_iso"
    case dueTime = "due_time"
    case dueTimeHHMM = "due_time_hhmm"
    case targetCalendarID = "target_calendar_id"
    case addedReminderID = "added_reminder_id"
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let fallback = try decoder.container(keyedBy: FallbackKeys.self)
    if container.contains(.id) {
      self.id = try container.decode(String.self, forKey: .id)
    } else {
      self.id = UUID().uuidString
    }
    self.title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
    self.detail = try container.decodeIfPresent(String.self, forKey: .detail) ?? ""
    self.dueDateISO =
      try container.decodeIfPresent(String.self, forKey: .dueDateISO)
      ?? fallback.decodeIfPresent(String.self, forKey: .dueDateISO)
      ?? fallback.decodeIfPresent(String.self, forKey: .dueDate)
    self.dueTimeHHMM =
      try container.decodeIfPresent(String.self, forKey: .dueTimeHHMM)
      ?? fallback.decodeIfPresent(String.self, forKey: .dueTimeHHMM)
      ?? fallback.decodeIfPresent(String.self, forKey: .dueTime)
    self.priority = try container.decodeIfPresent(String.self, forKey: .priority) ?? "medium"
    self.targetCalendarID =
      try container.decodeIfPresent(String.self, forKey: .targetCalendarID)
      ?? fallback.decodeIfPresent(String.self, forKey: .targetCalendarID)
    self.addedReminderID =
      try container.decodeIfPresent(String.self, forKey: .addedReminderID)
      ?? fallback.decodeIfPresent(String.self, forKey: .addedReminderID)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(title, forKey: .title)
    try container.encode(detail, forKey: .detail)
    try container.encodeIfPresent(dueDateISO, forKey: .dueDateISO)
    try container.encodeIfPresent(dueTimeHHMM, forKey: .dueTimeHHMM)
    try container.encode(priority, forKey: .priority)
    try container.encodeIfPresent(targetCalendarID, forKey: .targetCalendarID)
    try container.encodeIfPresent(addedReminderID, forKey: .addedReminderID)
  }

  public static func normalizePriority(_ raw: String) -> String {
    let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    switch key {
    case "high", "urgent", "p0", "p1", "高", "紧急", "重要":
      return "high"
    case "medium", "normal", "default", "p2", "中", "普通", "一般":
      return "medium"
    case "low", "minor", "p3", "低", "次要":
      return "low"
    case "none", "0", "无":
      return "none"
    default:
      return "medium"
    }
  }
}

public struct RawMailMessage: Identifiable, Codable, Equatable, Sendable {
  public var id: String { "\(accountName)|\(MailURLBuilder.normalizeMessageID(messageID))" }
  public var messageID: String
  public var accountName: String
  public var mailboxName: String
  public var senderName: String
  public var senderEmail: String
  public var subject: String
  public var receivedAt: Date
  public var content: String

  public init(
    messageID: String,
    accountName: String,
    mailboxName: String = "收件箱",
    senderName: String,
    senderEmail: String,
    subject: String,
    receivedAt: Date,
    content: String
  ) {
    self.messageID = messageID
    self.accountName = accountName
    self.mailboxName = mailboxName
    self.senderName = senderName
    self.senderEmail = senderEmail
    self.subject = subject
    self.receivedAt = receivedAt
    self.content = content
  }
}

public struct MailRecord: Identifiable, Codable, Equatable, Sendable {
  public var id: String
  public var messageID: String
  public var accountName: String
  public var mailboxName: String
  public var senderName: String
  public var senderEmail: String
  public var subject: String
  public var receivedAt: Date
  public var bodyText: String
  /// 仅用于旧版记录解码兼容，V2 默认为空字符串。
  public var category: String
  public var summary: String
  /// 应用内唯一三态：暂不处理（`.deferred`）/ 已添加待办事项（`.added`）/ 已忽略（`.ignored`）。
  public var lifecycleState: MailLifecycleState {
    didSet {
      if lifecycleState != .deferred {
        dismissedFromNotch = true
      }
    }
  }
  /// 实时新邮件初始为 `false`（在刘海展示卡片，同时应用状态已属于 `.deferred` 暂不处理）；
  /// 在刘海点击任意按钮或通过近 N 天手动拉取时设为 `true`。
  public var dismissedFromNotch: Bool
  public var todos: [MailExtractedTodo]
  public var analyzedAt: Date

  public var isVisibleInNotch: Bool {
    lifecycleState == .deferred && !dismissedFromNotch
  }

  /// 兼容旧版读写桥接：`.inNotch` 等价于 `lifecycleState == .deferred && !dismissedFromNotch`。
  public var notchStatus: MailNotchStatus {
    get {
      switch lifecycleState {
      case .deferred:
        return dismissedFromNotch ? .deferred : .inNotch
      case .added:
        return .added
      case .ignored:
        return .ignored
      }
    }
    set {
      switch newValue {
      case .inNotch:
        lifecycleState = .deferred
        dismissedFromNotch = false
      case .deferred:
        lifecycleState = .deferred
        dismissedFromNotch = true
      case .added:
        lifecycleState = .added
        dismissedFromNotch = true
      case .ignored:
        lifecycleState = .ignored
        dismissedFromNotch = true
      }
    }
  }

  public var messageURLString: String { MailURLBuilder.buildURLString(messageID: messageID) }

  public init(
    id: String? = nil,
    messageID: String,
    accountName: String,
    mailboxName: String = "收件箱",
    senderName: String,
    senderEmail: String,
    subject: String,
    receivedAt: Date,
    bodyText: String,
    category: String = "",
    summary: String,
    lifecycleState: MailLifecycleState = .deferred,
    dismissedFromNotch: Bool = false,
    todos: [MailExtractedTodo],
    analyzedAt: Date = Date()
  ) {
    if let id, !id.isEmpty {
      self.id = id
    } else {
      self.id = "\(accountName)|\(MailURLBuilder.normalizeMessageID(messageID))"
    }
    self.messageID = messageID
    self.accountName = accountName
    self.mailboxName = mailboxName
    self.senderName = senderName
    self.senderEmail = senderEmail
    self.subject = subject
    self.receivedAt = receivedAt
    self.bodyText = bodyText
    self.category = category
    self.summary = summary
    self.lifecycleState = lifecycleState
    self.dismissedFromNotch = lifecycleState == .deferred ? dismissedFromNotch : true
    self.todos = todos
    self.analyzedAt = analyzedAt
  }

  public init(
    id: String? = nil,
    messageID: String,
    accountName: String,
    mailboxName: String = "收件箱",
    senderName: String,
    senderEmail: String,
    subject: String,
    receivedAt: Date,
    bodyText: String,
    category: String = "",
    summary: String,
    notchStatus: MailNotchStatus,
    dismissedFromNotch: Bool? = nil,
    todos: [MailExtractedTodo],
    analyzedAt: Date = Date()
  ) {
    let mappedState: MailLifecycleState
    let mappedDismissed: Bool
    switch notchStatus {
    case .inNotch:
      mappedState = .deferred
      mappedDismissed = dismissedFromNotch ?? false
    case .deferred:
      mappedState = .deferred
      mappedDismissed = dismissedFromNotch ?? true
    case .added:
      mappedState = .added
      mappedDismissed = true
    case .ignored:
      mappedState = .ignored
      mappedDismissed = true
    }
    self.init(
      id: id,
      messageID: messageID,
      accountName: accountName,
      mailboxName: mailboxName,
      senderName: senderName,
      senderEmail: senderEmail,
      subject: subject,
      receivedAt: receivedAt,
      bodyText: bodyText,
      category: category,
      summary: summary,
      lifecycleState: mappedState,
      dismissedFromNotch: mappedDismissed,
      todos: todos,
      analyzedAt: analyzedAt
    )
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case messageID
    case accountName
    case mailboxName
    case senderName
    case senderEmail
    case subject
    case receivedAt
    case bodyText
    case category
    case summary
    case lifecycleState
    case dismissedFromNotch
    case notchStatus
    case todos
    case analyzedAt
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let messageID = try container.decode(String.self, forKey: .messageID)
    let accountName = try container.decode(String.self, forKey: .accountName)
    let rawID = try container.decodeIfPresent(String.self, forKey: .id)
    if let rawID, !rawID.isEmpty {
      self.id = rawID
    } else {
      self.id = "\(accountName)|\(MailURLBuilder.normalizeMessageID(messageID))"
    }
    self.messageID = messageID
    self.accountName = accountName
    self.mailboxName = try container.decodeIfPresent(String.self, forKey: .mailboxName) ?? "收件箱"
    self.senderName = try container.decodeIfPresent(String.self, forKey: .senderName) ?? ""
    self.senderEmail = try container.decodeIfPresent(String.self, forKey: .senderEmail) ?? ""
    self.subject = try container.decodeIfPresent(String.self, forKey: .subject) ?? ""
    self.receivedAt = try container.decode(Date.self, forKey: .receivedAt)
    self.bodyText = try container.decodeIfPresent(String.self, forKey: .bodyText) ?? ""
    self.category = try container.decodeIfPresent(String.self, forKey: .category) ?? ""
    self.summary = try container.decodeIfPresent(String.self, forKey: .summary) ?? ""
    self.todos = try container.decodeIfPresent([MailExtractedTodo].self, forKey: .todos) ?? []
    self.analyzedAt = try container.decodeIfPresent(Date.self, forKey: .analyzedAt) ?? Date()

    if let decodedLifecycle = try container.decodeIfPresent(MailLifecycleState.self, forKey: .lifecycleState) {
      self.lifecycleState = decodedLifecycle
      if decodedLifecycle == .deferred {
        if let explicitDismissed = try container.decodeIfPresent(Bool.self, forKey: .dismissedFromNotch) {
          self.dismissedFromNotch = explicitDismissed
        } else if let legacyStatus = try container.decodeIfPresent(MailNotchStatus.self, forKey: .notchStatus) {
          self.dismissedFromNotch = (legacyStatus != .inNotch)
        } else {
          self.dismissedFromNotch = false
        }
      } else {
        self.dismissedFromNotch = true
      }
    } else if let legacyStatus = try container.decodeIfPresent(MailNotchStatus.self, forKey: .notchStatus) {
      switch legacyStatus {
      case .inNotch:
        self.lifecycleState = .deferred
        self.dismissedFromNotch = try container.decodeIfPresent(Bool.self, forKey: .dismissedFromNotch) ?? false
      case .deferred:
        self.lifecycleState = .deferred
        self.dismissedFromNotch = try container.decodeIfPresent(Bool.self, forKey: .dismissedFromNotch) ?? true
      case .added:
        self.lifecycleState = .added
        self.dismissedFromNotch = true
      case .ignored:
        self.lifecycleState = .ignored
        self.dismissedFromNotch = true
      }
    } else {
      self.lifecycleState = .deferred
      self.dismissedFromNotch = try container.decodeIfPresent(Bool.self, forKey: .dismissedFromNotch) ?? true
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(messageID, forKey: .messageID)
    try container.encode(accountName, forKey: .accountName)
    try container.encode(mailboxName, forKey: .mailboxName)
    try container.encode(senderName, forKey: .senderName)
    try container.encode(senderEmail, forKey: .senderEmail)
    try container.encode(subject, forKey: .subject)
    try container.encode(receivedAt, forKey: .receivedAt)
    try container.encode(bodyText, forKey: .bodyText)
    try container.encode(category, forKey: .category)
    try container.encode(summary, forKey: .summary)
    try container.encode(lifecycleState, forKey: .lifecycleState)
    try container.encode(dismissedFromNotch, forKey: .dismissedFromNotch)
    try container.encode(notchStatus, forKey: .notchStatus)
    try container.encode(todos, forKey: .todos)
    try container.encode(analyzedAt, forKey: .analyzedAt)
  }

  /// 为当前邮件（或指定待办草稿）推断提醒日期与时刻：优先采用 AI 提取的 dueDateISO / dueTimeHHMM，缺失时本地解析主题与摘要。
  public func inferredDue(
    forTodoID todoID: String? = nil,
    calendar: Calendar = ReminderItem.gregorianCalendar
  ) -> InferredReminderDue? {
    let targetTodo: MailExtractedTodo?
    if let todoID {
      targetTodo = todos.first { $0.id == todoID }
    } else {
      targetTodo = todos.first { ($0.addedReminderID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? todos.first
    }
    return ReminderTimeInferrer.infer(
      dueDateISO: targetTodo?.dueDateISO,
      dueTimeHHMM: targetTodo?.dueTimeHHMM,
      fallbackTexts: [
        targetTodo?.title ?? "",
        targetTodo?.detail ?? "",
        subject,
        summary,
      ],
      referenceDate: receivedAt,
      calendar: calendar
    )
  }
}
