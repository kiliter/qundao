import Foundation

public struct InferredReminderDue: Equatable, Hashable, Sendable {
  public enum Source: String, Equatable, Hashable, Sendable {
    case ai
    case textRule
  }

  public let dueDate: Date
  public let hasTime: Bool
  public let hour: Int
  public let minute: Int
  public let source: Source
  public let rawCue: String?

  public init(
    dueDate: Date,
    hasTime: Bool,
    hour: Int = 9,
    minute: Int = 0,
    source: Source,
    rawCue: String? = nil
  ) {
    self.dueDate = dueDate
    self.hasTime = hasTime
    self.hour = hour
    self.minute = minute
    self.source = source
    self.rawCue = rawCue
  }

  public var dueDateISO: String {
    let comps = ReminderItem.gregorianCalendar.dateComponents([.year, .month, .day], from: dueDate)
    return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
  }

  public var dueTimeHHMM: String? {
    guard hasTime else { return nil }
    return String(format: "%02d:%02d", hour, minute)
  }

  /// 是否比默认「今天（全天）」更有信息量（带具体时刻或非今天日期）。
  public func isMoreSpecificThanToday(
    now: Date = Date(),
    calendar: Calendar = ReminderItem.gregorianCalendar
  ) -> Bool {
    if hasTime { return true }
    return !calendar.isDate(dueDate, inSameDayAs: now)
  }

  /// 面向 UI 胶囊的精简标签，例如「今日 16:00」「明天 14:00」「12-31」「2027-01-14」。
  public func shortLabel(
    now: Date = Date(),
    calendar: Calendar = ReminderItem.gregorianCalendar
  ) -> String {
    let todayStart = calendar.startOfDay(for: now)
    let targetStart = calendar.startOfDay(for: dueDate)
    let dayDiff = calendar.dateComponents([.day], from: todayStart, to: targetStart).day ?? 0

    let datePart: String
    switch dayDiff {
    case 0:
      datePart = hasTime ? "今日" : "今天"
    case 1:
      datePart = "明天"
    case 2:
      datePart = "后天"
    default:
      let nowYear = calendar.component(.year, from: todayStart)
      let targetComps = calendar.dateComponents([.year, .month, .day], from: targetStart)
      let y = targetComps.year ?? nowYear
      let m = targetComps.month ?? 1
      let d = targetComps.day ?? 1
      if y == nowYear {
        datePart = String(format: "%02d-%02d", m, d)
      } else {
        datePart = String(format: "%04d-%02d-%02d", y, m, d)
      }
    }

    if hasTime {
      return "\(datePart) \(String(format: "%02d:%02d", hour, minute))"
    }
    return datePart
  }

  public func smartBadgeLabel(
    now: Date = Date(),
    calendar: Calendar = ReminderItem.gregorianCalendar
  ) -> String {
    "智能：\(shortLabel(now: now, calendar: calendar))"
  }
}

public enum ReminderTimeInferrer {
  private enum Regexes {
    static let keywordNoiseRules: [(keyword: String, regex: NSRegularExpression)] = [
      ("统计周期", try! NSRegularExpression(pattern: #"统计周期[^\n，。；）\)]*"#)),
      ("受理时间", try! NSRegularExpression(pattern: #"受理时间[^\n，。；）\)]*"#)),
      ("巡检时间范围", try! NSRegularExpression(pattern: #"巡检时间范围[^\n，。；）\)]*"#)),
      ("生成时间", try! NSRegularExpression(pattern: #"生成时间[^\n，。；）\)]*"#)),
      ("REQ_", try! NSRegularExpression(pattern: #"REQ_\d{4}第\d+号"#)),
    ]
    static let filenameNoise = try! NSRegularExpression(pattern: #"\b\d{8,}\.[A-Za-z0-9]{2,5}\b"#)
    static let meetingIDNoise = try! NSRegularExpression(pattern: #"\b\d{3}-\d{3}-\d{4}\b"#)

    static let reschedule = try! NSRegularExpression(
      pattern: #"(?:改为|改到|调整为|改期至|延期至|推迟到)([^。\n！!？?]+)"#
    )
    static let fullYearMonthDay = try! NSRegularExpression(
      pattern: #"(?<![0-9A-Za-z])(20\d{2})\s*[年\-/]\s*(\d{1,2})\s*[月\-/]\s*(\d{1,2})\s*[日号]?(?![0-9A-Za-z])"#
    )
    static let monthDay = try! NSRegularExpression(
      pattern: #"(明年|下一年)?\s*(?<![0-9])(\d{1,2})\s*月\s*(\d{1,2})\s*[日号](?![0-9])"#
    )
    static let monthEnd = try! NSRegularExpression(
      pattern: #"(明年|下一年)?\s*(?<![0-9])(\d{1,2})\s*月底"#
    )
    static let withinDays = try! NSRegularExpression(
      pattern: #"([0-9]{1,2}|[一二两三四五六七])天(?:内|闭环|完成|前)"#
    )
    static let weekday = try! NSRegularExpression(
      pattern: #"(下周|本周|这周|周|星期)([一二三四五六日天])"#
    )
    static let exactColonTime = try! NSRegularExpression(
      pattern: #"(上午|早上|早晨|中午|下午|傍晚|晚上|今晚|明早|明晚)?\s*(?<![0-9])(\d{1,2})\s*[:：]\s*(\d{2})(?![0-9])"#
    )
    static let chineseHourTime = try! NSRegularExpression(
      pattern: #"(上午|早上|早晨|中午|下午|傍晚|晚上|今晚|明早|明晚)?\s*(?<![0-9])(\d{1,2})\s*[点时](半|(\d{1,2})\s*分?)?"#
    )
  }

  /// 统一推断入口：优先采用 AI 结构化输出（dueDateISO / dueTimeHHMM），缺失时依次从文本中做本地中文规则抽取。
  public static func infer(
    dueDateISO: String?,
    dueTimeHHMM: String?,
    fallbackTexts: [String] = [],
    referenceDate: Date = Date(),
    calendar: Calendar = ReminderItem.gregorianCalendar
  ) -> InferredReminderDue? {
    let isoDate = FastTimeParser.parseISODate(dueDateISO, calendar: calendar)
    let parsedTime = dueTimeHHMM.flatMap { FastTimeParser.parse($0) }

    if let isoDate {
      return InferredReminderDue(
        dueDate: isoDate,
        hasTime: parsedTime != nil,
        hour: parsedTime?.hour ?? 9,
        minute: parsedTime?.minute ?? 0,
        source: .ai,
        rawCue: [dueDateISO, dueTimeHHMM].compactMap { $0 }.joined(separator: " ")
      )
    }

    if let parsedTime {
      return InferredReminderDue(
        dueDate: calendar.startOfDay(for: referenceDate),
        hasTime: true,
        hour: parsedTime.hour,
        minute: parsedTime.minute,
        source: .ai,
        rawCue: dueTimeHHMM
      )
    }

    for text in fallbackTexts {
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      if let inferred = extractFromText(trimmed, referenceDate: referenceDate, calendar: calendar) {
        return inferred
      }
    }

    return nil
  }

  /// 从中文/混合办公文本中提取提醒日期与时刻；无法可靠提取时返回 nil。
  public static func extractFromText(
    _ rawText: String,
    referenceDate: Date,
    calendar: Calendar = ReminderItem.gregorianCalendar
  ) -> InferredReminderDue? {
    guard !rawText.isEmpty else { return nil }
    let cleaned = sanitizeNonDeadlineNoise(rawText)
    guard !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

    let refStart = calendar.startOfDay(for: referenceDate)

    // 若文本中存在“改为/改到/调整为/改期至”等改期表述，优先对改期后的后半段提取时刻/日期
    let prioritizedSegments = buildPrioritySegments(from: cleaned)

    var bestDate: Date?
    var bestTime: (hour: Int, minute: Int, exact: Bool)?
    var bestCue: String?

    for segment in prioritizedSegments {
      if bestDate == nil, let d = extractDate(from: segment, referenceStart: refStart, calendar: calendar) {
        bestDate = d.date
        bestCue = bestCue.map { "\(d.cue) \($0)" } ?? d.cue
      }
      if bestTime == nil, let t = extractTime(from: segment) {
        bestTime = (t.hour, t.minute, t.exact)
        bestCue = bestCue.map { "\($0) \(t.cue)" } ?? t.cue
      }
      if bestDate != nil && bestTime != nil {
        break
      }
    }

    if let d = bestDate {
      if let t = bestTime {
        return InferredReminderDue(
          dueDate: d,
          hasTime: true,
          hour: t.hour,
          minute: t.minute,
          source: .textRule,
          rawCue: bestCue
        )
      }
      return InferredReminderDue(
        dueDate: d,
        hasTime: false,
        hour: 9,
        minute: 0,
        source: .textRule,
        rawCue: bestCue
      )
    }

    // 仅命中精确时刻（如“16:30 评审”），默认归属到参考日期当天
    if let t = bestTime, t.exact {
      return InferredReminderDue(
        dueDate: refStart,
        hasTime: true,
        hour: t.hour,
        minute: t.minute,
        source: .textRule,
        rawCue: bestCue
      )
    }

    return nil
  }

  // MARK: - Preprocessing

  private static func sanitizeNonDeadlineNoise(_ text: String) -> String {
    var result = text
    for (keyword, regex) in Regexes.keywordNoiseRules where result.contains(keyword) {
      let range = NSRange(result.startIndex..., in: result)
      result = regex.stringByReplacingMatches(in: result, range: range, withTemplate: " ")
    }
    if result.contains(".") {
      let range = NSRange(result.startIndex..., in: result)
      result = Regexes.filenameNoise.stringByReplacingMatches(in: result, range: range, withTemplate: " ")
    }
    if result.contains("-") {
      let range = NSRange(result.startIndex..., in: result)
      result = Regexes.meetingIDNoise.stringByReplacingMatches(in: result, range: range, withTemplate: " ")
    }
    return result
  }

  private static func buildPrioritySegments(from text: String) -> [String] {
    guard text.contains("改") || text.contains("调整") || text.contains("延期") || text.contains("推迟") else {
      return [text]
    }
    var segments: [String] = []
    let ns = text as NSString
    let matches = Regexes.reschedule.matches(in: text, range: NSRange(location: 0, length: ns.length))
    for m in matches.reversed() where m.numberOfRanges > 1 {
      let sub = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
      if !sub.isEmpty {
        segments.append(sub)
      }
    }
    segments.append(text)
    return segments
  }

  // MARK: - Date Extraction

  private static let highConfidenceRelativeRules: [(String, Int)] = [
    ("大后天", 3),
    ("后天", 2), ("后日", 2),
    ("明天", 1), ("明日", 1), ("明早", 1), ("明晚", 1), ("次日", 1),
    ("今晚", 0), ("今早", 0), ("当天", 0), ("当日", 0),
    ("今天内", 0), ("今日内", 0), ("今天前", 0), ("今日前", 0),
    ("今天完成", 0), ("今日完成", 0), ("今天下班", 0),
  ]

  private static let genericTodayTokens: [String] = ["今天", "今日"]

  private static func extractDate(
    from text: String,
    referenceStart: Date,
    calendar: Calendar
  ) -> (date: Date, cue: String)? {
    let ns = text as NSString
    let fullRange = NSRange(location: 0, length: ns.length)

    // 1. 完整年月日：2026年12月15日 / 2026-12-15 / 2026/12/15
    if let m = Regexes.fullYearMonthDay.firstMatch(in: text, range: fullRange),
       let y = Int(ns.substring(with: m.range(at: 1))),
       let mo = Int(ns.substring(with: m.range(at: 2))),
       let d = Int(ns.substring(with: m.range(at: 3))),
       let date = FastTimeParser.makeVerifiedStartOfDay(year: y, month: mo, day: d, calendar: calendar) {
      return (date, ns.substring(with: m.range))
    }

    // 2. 月日：[明年]12月15日 / 12月15号
    if text.contains("月"),
       let m = Regexes.monthDay.firstMatch(in: text, range: fullRange),
       let mo = Int(ns.substring(with: m.range(at: 2))),
       let d = Int(ns.substring(with: m.range(at: 3))) {
      let explicitNextYear = m.range(at: 1).location != NSNotFound
      let year = resolveInferredYear(forMonth: mo, explicitNextYear: explicitNextYear, referenceStart: referenceStart, calendar: calendar)
      if let date = FastTimeParser.makeVerifiedStartOfDay(year: year, month: mo, day: d, calendar: calendar) {
        return (date, ns.substring(with: m.range).trimmingCharacters(in: .whitespaces))
      }
    }

    // 3. [明年]某月底 / 本月底 / 月底
    if text.contains("月底") {
      if let m = Regexes.monthEnd.firstMatch(in: text, range: fullRange),
         let mo = Int(ns.substring(with: m.range(at: 2))),
         (1...12).contains(mo) {
        let explicitNextYear = m.range(at: 1).location != NSNotFound
        let year = resolveInferredYear(forMonth: mo, explicitNextYear: explicitNextYear, referenceStart: referenceStart, calendar: calendar)
        if let date = lastDayOfMonth(year: year, month: mo, calendar: calendar) {
          return (date, ns.substring(with: m.range).trimmingCharacters(in: .whitespaces))
        }
      }
      if text.contains("本月底") || text.contains("月底前") || text.contains("月底完成") {
        let refComps = calendar.dateComponents([.year, .month], from: referenceStart)
        if let y = refComps.year, let mo = refComps.month,
           let date = lastDayOfMonth(year: y, month: mo, calendar: calendar) {
          return (date, "本月底")
        }
      }
    }

    // 4. 明确相对天：大后天 / 后天 / 明天 / 明早 / 明晚 / 今晚 / 今早 / 当天 / 今天内 等
    for (token, offset) in highConfidenceRelativeRules {
      if text.contains(token),
         let date = calendar.date(byAdding: .day, value: offset, to: referenceStart) {
        return (calendar.startOfDay(for: date), token)
      }
    }

    // 5. N天内 / N天闭环（如“3天内”“三天闭环”“30天闭环”）
    if text.contains("天"),
       let m = Regexes.withinDays.firstMatch(in: text, range: fullRange) {
      let rawNum = ns.substring(with: m.range(at: 1))
      if let days = parseSmallChineseOrArabicInt(rawNum), (1...90).contains(days),
         let date = calendar.date(byAdding: .day, value: days, to: referenceStart) {
        return (calendar.startOfDay(for: date), ns.substring(with: m.range))
      }
    }

    // 6. 星期几：下周X / 本周X / 这周X / 周X / 星期X（排在裸“今天/今日”之前，防止“今天开会要求周五交”被误判为今天）
    if (text.contains("周") || text.contains("星期")),
       let m = Regexes.weekday.firstMatch(in: text, range: fullRange) {
      let prefix = ns.substring(with: m.range(at: 1))
      let dayChar = ns.substring(with: m.range(at: 2))
      if let targetWeekday = weekdayNumber(for: dayChar),
         let date = resolveWeekday(targetWeekday, prefix: prefix, referenceStart: referenceStart, calendar: calendar) {
        return (date, ns.substring(with: m.range))
      }
    }

    // 7. 泛化“今天 / 今日”兜底
    for token in genericTodayTokens where text.contains(token) {
      return (referenceStart, token)
    }

    return nil
  }

  // MARK: - Time Extraction

  private static let periodRules: [(String, Int, Int)] = [
    ("下班前", 18, 0),
    ("今晚", 18, 0), ("今天晚上", 18, 0), ("傍晚", 18, 0),
    ("明晚", 19, 0), ("明天晚上", 19, 0),
    ("明早", 9, 0), ("明天早上", 9, 0), ("明天上午", 9, 0),
    ("今早", 9, 0), ("今天上午", 9, 0),
    ("下午", 14, 0),
    ("上午", 9, 0),
    ("中午", 12, 0),
    ("晚上", 19, 0),
  ]

  private static func extractTime(from text: String) -> (hour: Int, minute: Int, exact: Bool, cue: String)? {
    let ns = text as NSString
    let fullRange = NSRange(location: 0, length: ns.length)

    // 1. 精确时刻 HH:mm / HH：mm（可带 上午/下午/晚上/中午/今晚/明早 等前缀）
    if (text.contains(":") || text.contains("：")),
       let m = Regexes.exactColonTime.firstMatch(in: text, range: fullRange),
       let rawHour = Int(ns.substring(with: m.range(at: 2))),
       let minute = Int(ns.substring(with: m.range(at: 3))),
       (0...23).contains(rawHour),
       (0...59).contains(minute)
    {
      let period = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : nil
      let hour = adjustHourForPeriod(rawHour, period: period)
      return (hour, minute, true, ns.substring(with: m.range).trimmingCharacters(in: .whitespaces))
    }

    // 2. 中文时刻：下午4点半 / 16点30分 / 晚上8点
    if (text.contains("点") || text.contains("时")),
       let m = Regexes.chineseHourTime.firstMatch(in: text, range: fullRange),
       let rawHour = Int(ns.substring(with: m.range(at: 2))),
       (0...23).contains(rawHour)
    {
      let period = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : nil
      let suffix = m.range(at: 3).location != NSNotFound ? ns.substring(with: m.range(at: 3)) : ""
      let minute: Int
      if suffix == "半" {
        minute = 30
      } else if m.range(at: 4).location != NSNotFound,
                let parsedMin = Int(ns.substring(with: m.range(at: 4))),
                (0...59).contains(parsedMin) {
        minute = parsedMin
      } else {
        minute = 0
      }
      let hour = adjustHourForPeriod(rawHour, period: period)
      return (hour, minute, true, ns.substring(with: m.range).trimmingCharacters(in: .whitespaces))
    }

    // 3. 相对时段映射（无具体时刻时）
    for (token, hour, minute) in periodRules where text.contains(token) {
      return (hour, minute, false, token)
    }

    return nil
  }

  // MARK: - Helpers

  private static func resolveInferredYear(
    forMonth targetMonth: Int,
    explicitNextYear: Bool,
    referenceStart: Date,
    calendar: Calendar
  ) -> Int {
    let refComps = calendar.dateComponents([.year, .month], from: referenceStart)
    let baseYear = refComps.year ?? calendar.component(.year, from: Date())
    if explicitNextYear {
      return baseYear + 1
    }
    if let refMonth = refComps.month, refMonth >= 11, targetMonth <= 2 {
      return baseYear + 1
    }
    return baseYear
  }

  private static func adjustHourForPeriod(_ rawHour: Int, period: String?) -> Int {
    guard let period else { return rawHour }
    switch period {
    case "下午", "傍晚", "晚上", "今晚", "明晚":
      if rawHour >= 1 && rawHour <= 11 {
        return rawHour + 12
      }
      return rawHour
    case "中午":
      if rawHour >= 1 && rawHour <= 5 {
        return rawHour + 12
      }
      return rawHour
    default:
      return rawHour
    }
  }

  private static func lastDayOfMonth(year: Int, month: Int, calendar: Calendar) -> Date? {
    guard let firstDay = FastTimeParser.makeVerifiedStartOfDay(year: year, month: month, day: 1, calendar: calendar),
          let range = calendar.range(of: .day, in: .month, for: firstDay) else {
      return nil
    }
    return FastTimeParser.makeVerifiedStartOfDay(year: year, month: month, day: range.count, calendar: calendar)
  }

  private static func parseSmallChineseOrArabicInt(_ raw: String) -> Int? {
    if let n = Int(raw) { return n }
    switch raw {
    case "一": return 1
    case "二", "两": return 2
    case "三": return 3
    case "四": return 4
    case "五": return 5
    case "六": return 6
    case "七": return 7
    default: return nil
    }
  }

  /// Calendar weekday: 1 = Sunday, 2 = Monday, ..., 7 = Saturday
  private static func weekdayNumber(for char: String) -> Int? {
    switch char {
    case "日", "天": return 1
    case "一": return 2
    case "二": return 3
    case "三": return 4
    case "四": return 5
    case "五": return 6
    case "六": return 7
    default: return nil
    }
  }

  private static func resolveWeekday(
    _ targetWeekday: Int,
    prefix: String,
    referenceStart: Date,
    calendar: Calendar
  ) -> Date? {
    // 将周日映射为周一为首日的偏移 0..6（Mon=0, Tue=1, ..., Sun=6）
    func mondayIndex(_ weekday: Int) -> Int {
      (weekday + 5) % 7
    }
    let currentWeekday = calendar.component(.weekday, from: referenceStart)
    let currentIdx = mondayIndex(currentWeekday)
    let targetIdx = mondayIndex(targetWeekday)

    let dayOffset: Int
    if prefix == "下周" {
      dayOffset = (7 - currentIdx) + targetIdx
    } else if prefix == "本周" || prefix == "这周" {
      dayOffset = targetIdx - currentIdx
    } else {
      let diff = targetIdx - currentIdx
      dayOffset = diff >= 0 ? diff : (diff + 7)
    }

    guard let date = calendar.date(byAdding: .day, value: dayOffset, to: referenceStart) else {
      return nil
    }
    return calendar.startOfDay(for: date)
  }
}
