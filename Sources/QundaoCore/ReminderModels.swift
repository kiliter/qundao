import EventKit
import Foundation

// MARK: - Priority

public enum ReminderPriority: Int, CaseIterable, Identifiable, Codable, Sendable {
  case none = 0
  case low = 9
  case medium = 5
  case high = 1

  public var id: Int { rawValue }

  public init(ekPriority: Int) {
    switch ekPriority {
    case 1...4:
      self = .high
    case 5:
      self = .medium
    case 6...9:
      self = .low
    default:
      self = .none
    }
  }

  public init(mailPriorityString: String) {
    switch mailPriorityString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "high":
      self = .high
    case "medium":
      self = .medium
    case "low":
      self = .low
    default:
      self = .none
    }
  }

  public var mailPriorityString: String {
    switch self {
    case .high: return "high"
    case .medium: return "medium"
    case .low: return "low"
    case .none: return "none"
    }
  }

  public var displayName: String {
    switch self {
    case .none: return "无"
    case .low: return "低"
    case .medium: return "中"
    case .high: return "高"
    }
  }

  public var filterDisplayName: String {
    switch self {
    case .none: return "无优先级"
    case .low: return "低优先级 (!)"
    case .medium: return "中优先级 (!!)"
    case .high: return "高优先级 (!!!)"
    }
  }

  public var badgeSymbol: String? {
    switch self {
    case .none: return nil
    case .low: return "!"
    case .medium: return "!!"
    case .high: return "!!!"
    }
  }

  public var sortWeight: Int {
    switch self {
    case .high: return 3
    case .medium: return 2
    case .low: return 1
    case .none: return 0
    }
  }
}

// MARK: - Recurrence

public enum ReminderRecurrence: String, CaseIterable, Identifiable, Codable, Sendable {
  case none
  case hourly
  case daily
  case weekdays
  case weekends
  case weekly
  case biweekly
  case monthly
  case quarterly
  case semiannual
  case yearly

  public var id: String { rawValue }

  /// Public EventKit `EKRecurrenceFrequency` supports daily/weekly/monthly/yearly only.
  public var isSupportedByEventKit: Bool {
    self != .hourly
  }

  public static let eventKitSupportedCases: [ReminderRecurrence] = allCases.filter(\.isSupportedByEventKit)

  public var displayName: String {
    switch self {
    case .none: return "永不"
    case .hourly: return "每小时"
    case .daily: return "每天"
    case .weekdays: return "工作日"
    case .weekends: return "周末"
    case .weekly: return "每周"
    case .biweekly: return "每两周"
    case .monthly: return "每月"
    case .quarterly: return "每 3 个月"
    case .semiannual: return "每 6 个月"
    case .yearly: return "每年"
    }
  }

  public func toEKRecurrenceRule() -> EKRecurrenceRule? {
    switch self {
    case .none, .hourly:
      return nil
    case .daily:
      return EKRecurrenceRule(recurrenceWith: .daily, interval: 1, end: nil)
    case .weekdays:
      let days: [EKRecurrenceDayOfWeek] = [
        EKRecurrenceDayOfWeek(.monday),
        EKRecurrenceDayOfWeek(.tuesday),
        EKRecurrenceDayOfWeek(.wednesday),
        EKRecurrenceDayOfWeek(.thursday),
        EKRecurrenceDayOfWeek(.friday),
      ]
      return EKRecurrenceRule(
        recurrenceWith: .weekly,
        interval: 1,
        daysOfTheWeek: days,
        daysOfTheMonth: nil,
        monthsOfTheYear: nil,
        weeksOfTheYear: nil,
        daysOfTheYear: nil,
        setPositions: nil,
        end: nil
      )
    case .weekends:
      let days: [EKRecurrenceDayOfWeek] = [
        EKRecurrenceDayOfWeek(.saturday),
        EKRecurrenceDayOfWeek(.sunday),
      ]
      return EKRecurrenceRule(
        recurrenceWith: .weekly,
        interval: 1,
        daysOfTheWeek: days,
        daysOfTheMonth: nil,
        monthsOfTheYear: nil,
        weeksOfTheYear: nil,
        daysOfTheYear: nil,
        setPositions: nil,
        end: nil
      )
    case .weekly:
      return EKRecurrenceRule(recurrenceWith: .weekly, interval: 1, end: nil)
    case .biweekly:
      return EKRecurrenceRule(recurrenceWith: .weekly, interval: 2, end: nil)
    case .monthly:
      return EKRecurrenceRule(recurrenceWith: .monthly, interval: 1, end: nil)
    case .quarterly:
      return EKRecurrenceRule(recurrenceWith: .monthly, interval: 3, end: nil)
    case .semiannual:
      return EKRecurrenceRule(recurrenceWith: .monthly, interval: 6, end: nil)
    case .yearly:
      return EKRecurrenceRule(recurrenceWith: .yearly, interval: 1, end: nil)
    }
  }

  public static func from(rules: [EKRecurrenceRule]?) -> ReminderRecurrence {
    guard let rule = rules?.first else { return .none }
    switch rule.frequency {
    case .daily:
      return .daily
    case .weekly:
      if rule.interval == 2 {
        return .biweekly
      }
      if let days = rule.daysOfTheWeek, !days.isEmpty {
        let weekdaysSet = Set(days.map(\.dayOfTheWeek))
        let workdays: Set<EKWeekday> = [.monday, .tuesday, .wednesday, .thursday, .friday]
        let weekendDays: Set<EKWeekday> = [.saturday, .sunday]
        if weekdaysSet == workdays {
          return .weekdays
        }
        if weekdaysSet == weekendDays {
          return .weekends
        }
      }
      return .weekly
    case .monthly:
      switch rule.interval {
      case 3: return .quarterly
      case 6: return .semiannual
      default: return .monthly
      }
    case .yearly:
      return .yearly
    @unknown default:
      return .none
    }
  }
}

// MARK: - Early Reminder

public enum EarlyReminderOption: String, CaseIterable, Identifiable, Codable, Sendable {
  case none
  case m5
  case m15
  case m30
  case h1
  case h2
  case d1
  case d2
  case w1
  case mo1

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .none: return "无"
    case .m5: return "提前 5 分钟"
    case .m15: return "提前 15 分钟"
    case .m30: return "提前 30 分钟"
    case .h1: return "提前 1 小时"
    case .h2: return "提前 2 小时"
    case .d1: return "提前 1 天"
    case .d2: return "提前 2 天"
    case .w1: return "提前 1 周"
    case .mo1: return "提前 1 个月"
    }
  }

  /// Negative offset relative to the reminder date/time.
  public var offsetSeconds: TimeInterval? {
    switch self {
    case .none: return nil
    case .m5: return -5 * 60
    case .m15: return -15 * 60
    case .m30: return -30 * 60
    case .h1: return -3600
    case .h2: return -2 * 3600
    case .d1: return -24 * 3600
    case .d2: return -2 * 24 * 3600
    case .w1: return -7 * 24 * 3600
    case .mo1: return -30 * 24 * 3600
    }
  }

  public static func from(offsetSeconds: TimeInterval) -> EarlyReminderOption {
    guard offsetSeconds < -30 else { return .none }
    var bestOption: EarlyReminderOption?
    var bestDelta: TimeInterval = .greatestFiniteMagnitude
    for option in allCases {
      guard let target = option.offsetSeconds else { continue }
      let delta = abs(target - offsetSeconds)
      if delta < bestDelta {
        bestDelta = delta
        bestOption = option
      }
    }
    guard let bestOption, bestDelta <= 6 * 3600 else {
      return .none
    }
    return bestOption
  }
}

// MARK: - Quick Reminder Due Presets (Default = Today 当天)

public enum ReminderDuePreset: String, CaseIterable, Identifiable, Codable, Sendable {
  case today
  case today18
  case tomorrow09
  case friday18
  case nextMonday09
  case noDate

  public var id: String { rawValue }

  public static let quickAddPresets: [ReminderDuePreset] = [
    .today,
    .today18,
    .tomorrow09,
    .friday18,
  ]

  public var displayName: String {
    switch self {
    case .today: return "今天"
    case .today18: return "今天 18:00"
    case .tomorrow09: return "明天 09:00"
    case .friday18: return "周五 18:00"
    case .nextMonday09: return "下周一 09:00"
    case .noDate: return "不设日期"
    }
  }

  public var shortBadge: String {
    switch self {
    case .today: return "今天 [默认]"
    case .today18: return "今天 18:00"
    case .tomorrow09: return "明天 09:00"
    case .friday18: return "周五 18:00"
    case .nextMonday09: return "下周一 09:00"
    case .noDate: return "不设日期"
    }
  }

  public func resolve(
    now: Date = Date(),
    calendar: Calendar = .current
  ) -> (dueDate: Date?, hasTime: Bool, hour: Int, minute: Int) {
    let todayStart = calendar.startOfDay(for: now)
    switch self {
    case .today:
      return (dueDate: todayStart, hasTime: false, hour: 9, minute: 0)
    case .today18:
      return (dueDate: todayStart, hasTime: true, hour: 18, minute: 0)
    case .tomorrow09:
      let tomorrow = calendar.date(byAdding: .day, value: 1, to: todayStart)
        ?? todayStart.addingTimeInterval(86400)
      return (dueDate: calendar.startOfDay(for: tomorrow), hasTime: true, hour: 9, minute: 0)
    case .friday18:
      // Foundation Calendar weekday: 1=Sun, 2=Mon, ..., 6=Fri, 7=Sat
      let weekday = calendar.component(.weekday, from: now)
      let daysToAdd: Int
      if weekday == 6 {
        var today18Comps = calendar.dateComponents([.year, .month, .day], from: todayStart)
        today18Comps.hour = 18
        today18Comps.minute = 0
        today18Comps.second = 0
        if let today18Date = calendar.date(from: today18Comps), now < today18Date {
          daysToAdd = 0
        } else {
          daysToAdd = 7
        }
      } else {
        daysToAdd = (6 - weekday + 7) % 7
      }
      let targetDay = calendar.date(byAdding: .day, value: daysToAdd, to: todayStart) ?? todayStart
      return (dueDate: calendar.startOfDay(for: targetDay), hasTime: true, hour: 18, minute: 0)
    case .nextMonday09:
      let weekday = calendar.component(.weekday, from: now)
      let daysToAdd = weekday == 2 ? 7 : ((2 - weekday + 7) % 7)
      let targetDay = calendar.date(byAdding: .day, value: daysToAdd, to: todayStart) ?? todayStart
      return (dueDate: calendar.startOfDay(for: targetDay), hasTime: true, hour: 9, minute: 0)
    case .noDate:
      return (dueDate: nil, hasTime: false, hour: 9, minute: 0)
    }
  }

  public func matches(
    dueDate: Date?,
    hasTime: Bool,
    hour: Int,
    minute: Int,
    now: Date = Date(),
    calendar: Calendar = .current
  ) -> Bool {
    if self == .noDate {
      return dueDate == nil
    }
    let resolved = resolve(now: now, calendar: calendar)
    guard let dueDate, let targetDate = resolved.dueDate,
          calendar.isDate(dueDate, inSameDayAs: targetDate) else {
      return false
    }
    if !resolved.hasTime {
      return !hasTime
    }
    return hasTime && hour == resolved.hour && minute == resolved.minute
  }
}

// MARK: - Sidebar Views & Sorting

public enum ReminderSmartView: String, CaseIterable, Identifiable, Codable, Sendable {
  case today
  case overdue
  case scheduled
  case highPriority
  case all
  case completed

  public var id: String { rawValue }

  public var title: String {
    switch self {
    case .today: return "今天"
    case .overdue: return "已逾期"
    case .scheduled: return "计划"
    case .highPriority: return "高优先"
    case .all: return "全部"
    case .completed: return "已完成"
    }
  }

  public var headerTitle: String {
    switch self {
    case .today: return "今天"
    case .overdue: return "已逾期"
    case .scheduled: return "计划日程"
    case .highPriority: return "高优先级"
    case .all: return "全部提醒事项"
    case .completed: return "已完成记录"
    }
  }

  public var symbolName: String {
    switch self {
    case .today: return "calendar"
    case .overdue: return "exclamationmark.circle.fill"
    case .scheduled: return "clock.fill"
    case .highPriority: return "flag.fill"
    case .all: return "tray.fill"
    case .completed: return "checkmark"
    }
  }

  public var accentHex: String {
    switch self {
    case .today: return "#0B6BCB"
    case .overdue: return "#E60012"
    case .scheduled: return "#D97706"
    case .highPriority: return "#E60012"
    case .all: return "#111112"
    case .completed: return "#1D8348"
    }
  }
}

public enum ReminderSortOrder: String, CaseIterable, Identifiable, Codable, Sendable {
  case remindTime
  case priority
  case createdAt
  case title

  public var id: String { rawValue }

  public var displayName: String {
    switch self {
    case .remindTime: return "按提醒时间"
    case .priority: return "按优先级"
    case .createdAt: return "按创建时间"
    case .title: return "按标题"
    }
  }
}

public enum ReminderSidebarSelection: Equatable, Hashable, Sendable {
  case smart(ReminderSmartView)
  case list(String)
}

public enum RemindersAuthState: Equatable, Sendable {
  case notDetermined
  case fullAccess
  case denied
  case restricted
  case writeOnly

  public var isAuthorized: Bool {
    self == .fullAccess
  }
}

// MARK: - Domain Entities

public struct ReminderSourceInfo: Identifiable, Equatable, Hashable, Codable, Sendable {
  public let id: String
  public let title: String

  public init(id: String, title: String) {
    self.id = id
    self.title = title
  }
}

public struct ReminderCalendarItem: Identifiable, Equatable, Hashable, Codable, Sendable {
  public let id: String
  public var title: String
  public var colorHex: String
  public let sourceTitle: String
  public let sourceIdentifier: String
  public let isDefault: Bool
  public let allowsModifications: Bool

  public init(
    id: String,
    title: String,
    colorHex: String,
    sourceTitle: String,
    sourceIdentifier: String = "",
    isDefault: Bool = false,
    allowsModifications: Bool = true
  ) {
    self.id = id
    self.title = title
    self.colorHex = colorHex
    self.sourceTitle = sourceTitle
    self.sourceIdentifier = sourceIdentifier
    self.isDefault = isDefault
    self.allowsModifications = allowsModifications
  }
}

public struct ReminderDateBoundaries: Sendable {
  public let now: Date
  public let yesterdayStart: Date
  public let todayStart: Date
  public let tomorrowStart: Date
  public let dayAfterTomorrowStart: Date

  public init(now: Date = Date(), calendar: Calendar = .current) {
    self.now = now
    let today = calendar.startOfDay(for: now)
    self.todayStart = today
    self.yesterdayStart = calendar.date(byAdding: .day, value: -1, to: today) ?? today.addingTimeInterval(-86400)
    self.tomorrowStart = calendar.date(byAdding: .day, value: 1, to: today) ?? today.addingTimeInterval(86400)
    self.dayAfterTomorrowStart = calendar.date(byAdding: .day, value: 2, to: today) ?? today.addingTimeInterval(172800)
  }
}

public struct ReminderItem: Identifiable, Equatable, Hashable, Codable, Sendable {
  public let id: String
  public var externalId: String?
  public var calendarId: String
  public var title: String
  public var notes: String
  public var urlString: String
  public var dueDate: Date?
  public var hasTime: Bool
  public var dueTimeHour: Int
  public var dueTimeMinute: Int
  public var isUrgent: Bool
  public var recurrence: ReminderRecurrence
  public var earlyReminder: EarlyReminderOption
  public var priority: ReminderPriority
  public var isCompleted: Bool
  public var completionDate: Date?
  public var creationDate: Date?
  public var lastModifiedDate: Date?

  public var isMailLink: Bool {
    MailURLBuilder.isMailDeepLink(urlString)
  }

  public var isWeChatLink: Bool {
    WeChatDeepLinkBuilder.parse(urlString) != nil
  }

  public var isPulseLink: Bool {
    PulseDeepLinkBuilder.parse(urlString) != nil
  }

  public static var gregorianCalendar: Calendar {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = .autoupdatingCurrent
    return cal
  }

  public var dueDateTime: Date? {
    Self.computeDueDateTime(
      dueDate: dueDate,
      hasTime: hasTime,
      dueTimeHour: dueTimeHour,
      dueTimeMinute: dueTimeMinute,
      isUrgent: isUrgent
    )
  }

  public init(
    id: String,
    externalId: String? = nil,
    calendarId: String,
    title: String,
    notes: String = "",
    urlString: String = "",
    dueDate: Date? = nil,
    hasTime: Bool = false,
    dueTimeHour: Int = 9,
    dueTimeMinute: Int = 0,
    isUrgent: Bool = false,
    recurrence: ReminderRecurrence = .none,
    earlyReminder: EarlyReminderOption = .none,
    priority: ReminderPriority = .none,
    isCompleted: Bool = false,
    completionDate: Date? = nil,
    creationDate: Date? = nil,
    lastModifiedDate: Date? = nil
  ) {
    self.id = id
    self.externalId = externalId
    self.calendarId = calendarId
    self.title = title
    self.notes = notes
    self.urlString = urlString
    self.dueDate = dueDate
    self.hasTime = hasTime
    self.dueTimeHour = dueTimeHour
    self.dueTimeMinute = dueTimeMinute
    self.isUrgent = isUrgent
    self.recurrence = recurrence
    self.earlyReminder = earlyReminder
    self.priority = priority
    self.isCompleted = isCompleted
    self.completionDate = completionDate
    self.creationDate = creationDate
    self.lastModifiedDate = lastModifiedDate
  }

  private static func computeDueDateTime(
    dueDate: Date?,
    hasTime: Bool,
    dueTimeHour: Int,
    dueTimeMinute: Int,
    isUrgent: Bool
  ) -> Date? {
    guard let dueDate else { return nil }
    var comps = gregorianCalendar.dateComponents([.year, .month, .day], from: dueDate)
    if hasTime || isUrgent {
      comps.hour = dueTimeHour
      comps.minute = dueTimeMinute
      comps.second = 0
    } else {
      comps.hour = 23
      comps.minute = 59
      comps.second = 59
    }
    return gregorianCalendar.date(from: comps)
  }

  public var alarmAnchorDate: Date? {
    guard let dueDate else { return nil }
    var comps = Self.gregorianCalendar.dateComponents([.year, .month, .day], from: dueDate)
    comps.hour = hasTime || isUrgent ? dueTimeHour : 9
    comps.minute = hasTime || isUrgent ? dueTimeMinute : 0
    comps.second = 0
    return Self.gregorianCalendar.date(from: comps)
  }

  public func isOverdue(now: Date = Date()) -> Bool {
    isOverdue(using: ReminderDateBoundaries(now: now))
  }

  public func isOverdue(using boundaries: ReminderDateBoundaries) -> Bool {
    guard !isCompleted, let dueDate else { return false }
    if hasTime || isUrgent {
      if dueDate < boundaries.todayStart { return true }
      if dueDate >= boundaries.tomorrowStart { return false }
      guard let target = dueDateTime else { return false }
      return target < boundaries.now
    } else {
      return dueDate < boundaries.todayStart
    }
  }

  public func isDueToday(now: Date = Date()) -> Bool {
    isDueToday(using: ReminderDateBoundaries(now: now))
  }

  public func isDueToday(using boundaries: ReminderDateBoundaries) -> Bool {
    guard let dueDate else { return false }
    return dueDate >= boundaries.todayStart && dueDate < boundaries.tomorrowStart
  }

  public var formattedTimeString: String {
    String(format: "%02d:%02d", dueTimeHour, dueTimeMinute)
  }

  public func friendlyDateTimeText(now: Date = Date()) -> String {
    Self.formatFriendlyDateTime(
      dueDate: dueDate,
      hasTime: hasTime,
      hour: dueTimeHour,
      minute: dueTimeMinute,
      now: now
    )
  }

  public func compactDueBadgeText(now: Date = Date()) -> String? {
    let cal = Calendar.current
    return compactDueBadgeText(using: ReminderDateBoundaries(now: now, calendar: cal), calendar: cal)
  }

  public func compactDueBadgeText(using boundaries: ReminderDateBoundaries, calendar: Calendar = .current) -> String? {
    guard let dueDate else { return nil }
    let dateLabel: String
    if dueDate >= boundaries.todayStart && dueDate < boundaries.tomorrowStart {
      dateLabel = "今天"
    } else if dueDate >= boundaries.tomorrowStart && dueDate < boundaries.dayAfterTomorrowStart {
      dateLabel = "明天"
    } else if dueDate >= boundaries.yesterdayStart && dueDate < boundaries.todayStart {
      dateLabel = "昨天"
    } else {
      let comps = calendar.dateComponents([.month, .day], from: dueDate)
      dateLabel = "\(comps.month ?? 1)/\(comps.day ?? 1)"
    }
    if hasTime || isUrgent {
      return "\(dateLabel) \(formattedTimeString)"
    }
    return dateLabel
  }

  private static let weekdayNames = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]

  public static func formatFriendlyDateTime(
    dueDate: Date?,
    hasTime: Bool,
    hour: Int,
    minute: Int,
    now: Date = Date()
  ) -> String {
    guard let dueDate else { return "未设置" }
    let cal = Calendar.current
    let comps = cal.dateComponents([.month, .day, .weekday], from: dueDate)
    let month = comps.month ?? 1
    let day = comps.day ?? 1
    let wkIndex = comps.weekday ?? 1
    let wk = weekdayNames.indices.contains(wkIndex) ? weekdayNames[wkIndex] : ""

    let prefix: String
    if cal.isDate(dueDate, inSameDayAs: now) {
      prefix = "今天 (\(month)/\(day) \(wk))"
    } else if let tomorrow = cal.date(byAdding: .day, value: 1, to: now),
              cal.isDate(dueDate, inSameDayAs: tomorrow) {
      prefix = "明天 (\(month)/\(day) \(wk))"
    } else if let yesterday = cal.date(byAdding: .day, value: -1, to: now),
              cal.isDate(dueDate, inSameDayAs: yesterday) {
      prefix = "昨天 (\(month)/\(day) \(wk))"
    } else {
      prefix = "\(month)月\(day)日 \(wk)"
    }

    if hasTime {
      return String(format: "%@ · %02d:%02d", prefix, hour, minute)
    }
    return "\(prefix) · 全天"
  }
}

public struct ReminderDraft: Equatable, Codable, Sendable {
  public var calendarId: String
  public var title: String
  public var notes: String
  public var urlString: String
  public var dueDate: Date?
  public var hasTime: Bool
  public var dueTimeHour: Int
  public var dueTimeMinute: Int
  public var isUrgent: Bool
  public var recurrence: ReminderRecurrence
  public var earlyReminder: EarlyReminderOption
  public var priority: ReminderPriority

  public init(
    calendarId: String,
    title: String,
    notes: String = "",
    urlString: String = "",
    dueDate: Date? = nil,
    hasTime: Bool = false,
    dueTimeHour: Int = 9,
    dueTimeMinute: Int = 0,
    isUrgent: Bool = false,
    recurrence: ReminderRecurrence = .none,
    earlyReminder: EarlyReminderOption = .none,
    priority: ReminderPriority = .none
  ) {
    self.calendarId = calendarId
    self.title = title
    self.notes = notes
    self.urlString = urlString
    self.dueDate = dueDate
    self.hasTime = hasTime
    self.dueTimeHour = dueTimeHour
    self.dueTimeMinute = dueTimeMinute
    self.isUrgent = isUrgent
    self.recurrence = recurrence
    self.earlyReminder = earlyReminder
    self.priority = priority
  }
}

public struct ReminderHudToast: Identifiable, Equatable, Sendable {
  public let id: UUID
  public let message: String
  public let tag: String?
  public let canUndo: Bool

  public init(id: UUID = UUID(), message: String, tag: String? = nil, canUndo: Bool = false) {
    self.id = id
    self.message = message
    self.tag = tag
    self.canUndo = canUndo
  }
}

// MARK: - Fast Time & ISO Date Parser

public enum FastTimeParser {
  /// Parses flexible user-typed times such as `1430`, `930`, `14:35`, `14：35`, `14.35`, `9`.
  public static func parse(_ raw: String) -> (hour: Int, minute: Int)? {
    let normalized = raw
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .replacingOccurrences(of: "：", with: ":")
      .replacingOccurrences(of: ".", with: ":")
    guard !normalized.isEmpty else { return nil }

    let hour: Int
    let minute: Int

    if normalized.contains(":") {
      let parts = normalized.split(separator: ":", omittingEmptySubsequences: false)
      guard parts.count == 2,
            let h = Int(parts[0]),
            let m = Int(parts[1]),
            !parts[0].isEmpty,
            !parts[1].isEmpty else {
        return nil
      }
      hour = h
      minute = m
    } else if normalized.allSatisfy(\.isNumber), (1...4).contains(normalized.count) {
      switch normalized.count {
      case 1, 2:
        guard let h = Int(normalized) else { return nil }
        hour = h
        minute = 0
      case 3:
        let idx = normalized.index(normalized.startIndex, offsetBy: 1)
        guard let h = Int(normalized[..<idx]), let m = Int(normalized[idx...]) else { return nil }
        hour = h
        minute = m
      case 4:
        let idx = normalized.index(normalized.startIndex, offsetBy: 2)
        guard let h = Int(normalized[..<idx]), let m = Int(normalized[idx...]) else { return nil }
        hour = h
        minute = m
      default:
        return nil
      }
    } else {
      return nil
    }

    guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
    return (hour, minute)
  }

  /// Strictly constructs and validates a calendar date (rejecting invalid days like Feb 30), returning `startOfDay`.
  public static func makeVerifiedStartOfDay(
    year: Int,
    month: Int,
    day: Int,
    calendar: Calendar = ReminderItem.gregorianCalendar
  ) -> Date? {
    guard (1...12).contains(month), (1...31).contains(day) else { return nil }
    var comps = DateComponents()
    comps.calendar = calendar
    comps.timeZone = calendar.timeZone
    comps.year = year
    comps.month = month
    comps.day = day
    guard let date = calendar.date(from: comps) else { return nil }
    let verified = calendar.dateComponents([.year, .month, .day], from: date)
    guard verified.year == year, verified.month == month, verified.day == day else {
      return nil
    }
    return calendar.startOfDay(for: date)
  }

  /// Strictly parses `"yyyy-MM-dd"` into `startOfDay` in the provided calendar.
  public static func parseISODate(_ raw: String?, calendar: Calendar = ReminderItem.gregorianCalendar) -> Date? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    let parts = trimmed.split(separator: "-", omittingEmptySubsequences: false)
    guard parts.count == 3,
          parts[0].count == 4,
          let year = Int(parts[0]),
          let month = Int(parts[1]),
          let day = Int(parts[2]) else {
      return nil
    }
    return makeVerifiedStartOfDay(year: year, month: month, day: day, calendar: calendar)
  }
}

// MARK: - WeChat Deep Link Builder

public enum WeChatDeepLinkBuilder {
  private static let strictQueryValueAllowed: CharacterSet = {
    var set = CharacterSet.alphanumerics
    set.insert(charactersIn: "-._~")
    return set
  }()

  public static func buildURLString(accountID: String, groupID: String, recordID: String) -> String {
    let cleanAccount = accountID.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanGroup = groupID.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanRecord = recordID.trimmingCharacters(in: .whitespacesAndNewlines)
    let encAccount = cleanAccount.addingPercentEncoding(withAllowedCharacters: strictQueryValueAllowed) ?? cleanAccount
    let encGroup = cleanGroup.addingPercentEncoding(withAllowedCharacters: strictQueryValueAllowed) ?? cleanGroup
    let encRecord = cleanRecord.addingPercentEncoding(withAllowedCharacters: strictQueryValueAllowed) ?? cleanRecord
    return "qundao://wechat?account=\(encAccount)&group=\(encGroup)&record=\(encRecord)"
  }

  public static func parse(_ urlString: String) -> (accountID: String, groupID: String, recordID: String)? {
    guard !urlString.isEmpty else { return nil }
    let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > 16,
          trimmed.range(of: "qundao://wechat", options: [.anchored, .caseInsensitive]) != nil,
          let comps = URLComponents(string: trimmed),
          comps.scheme?.lowercased() == "qundao",
          comps.host?.lowercased() == "wechat",
          let items = comps.queryItems else {
      return nil
    }

    var accountID: String?
    var groupID: String?
    var recordID: String?
    for item in items {
      switch item.name {
      case "account":
        accountID = item.value
      case "group":
        groupID = item.value
      case "record":
        recordID = item.value
      default:
        break
      }
    }

    guard let accountID,
          let groupID, !groupID.isEmpty,
          let recordID, !recordID.isEmpty else {
      return nil
    }
    return (accountID: accountID, groupID: groupID, recordID: recordID)
  }
}

// MARK: - System Pulse Alert Deep Link Builder

public enum PulseDeepLinkBuilder {
  private static let strictQueryValueAllowed: CharacterSet = {
    var set = CharacterSet.alphanumerics
    set.insert(charactersIn: "-._~")
    return set
  }()

  public static func buildURLString(alertID: String) -> String {
    let cleanID = alertID.trimmingCharacters(in: .whitespacesAndNewlines)
    let encoded = cleanID.addingPercentEncoding(withAllowedCharacters: strictQueryValueAllowed) ?? cleanID
    return "qundao://pulse?alert=\(encoded)"
  }

  public static func parse(_ urlString: String) -> String? {
    guard !urlString.isEmpty else { return nil }
    let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.count > 14,
          trimmed.range(of: "qundao://pulse", options: [.anchored, .caseInsensitive]) != nil,
          let comps = URLComponents(string: trimmed),
          comps.scheme?.lowercased() == "qundao",
          comps.host?.lowercased() == "pulse",
          let items = comps.queryItems
    else {
      return nil
    }
    guard let alertID = items.first(where: { $0.name == "alert" })?.value?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !alertID.isEmpty
    else {
      return nil
    }
    return alertID
  }
}
