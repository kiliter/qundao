import CoreFoundation
import Foundation

/// 线程安全复用的核心日期与时间格式化工具，消除热路径重复实例化 DateFormatter / NSRegularExpression 的开销。
public enum QundaoFormatters {
  private static let lock = NSLock()

  private static let logDayFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter
  }()

  private static let summaryReferenceFormatter: DateFormatter = {
    let formatter = DateFormatter()
    var calendar = Calendar(identifier: .gregorian)
    calendar.locale = Locale(identifier: "zh_CN")
    formatter.calendar = calendar
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = "yyyy-MM-dd HH:mm EEE"
    return formatter
  }()

  private static let mailReferenceFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss EEEE ZZZZZ"
    return formatter
  }()

  private static let isoDateRegex: NSRegularExpression = {
    // 静态有效模式，仅编译一次
    try! NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}$"#)
  }()

  private static let hhmmRegex: NSRegularExpression = {
    try! NSRegularExpression(pattern: #"^(?:[01]\d|2[0-3]):[0-5]\d$"#)
  }()

  private static let singleHourHHMMRegex: NSRegularExpression = {
    try! NSRegularExpression(pattern: #"^\d:[0-5]\d$"#)
  }()

  /// 生成日志文件按日分片日期前缀（yyyy-MM-dd）。
  public static func formatLogDay(_ date: Date, timeZone: TimeZone = .current) -> String {
    lock.lock()
    defer { lock.unlock() }
    if logDayFormatter.timeZone != timeZone {
      logDayFormatter.timeZone = timeZone
    }
    return logDayFormatter.string(from: date)
  }

  /// 群聊摘要模型输入参考时间（yyyy-MM-dd HH:mm EEE，中文星期）。
  public static func formatSummaryReferenceDate(_ date: Date, timeZone: TimeZone = .current) -> String {
    lock.lock()
    defer { lock.unlock() }
    if summaryReferenceFormatter.timeZone != timeZone {
      summaryReferenceFormatter.timeZone = timeZone
    }
    if summaryReferenceFormatter.calendar.timeZone != timeZone {
      summaryReferenceFormatter.calendar.timeZone = timeZone
    }
    return summaryReferenceFormatter.string(from: date)
  }

  /// 邮件摘要模型输入参考时间（yyyy-MM-dd HH:mm:ss EEEE ZZZZZ）。
  public static func formatMailReferenceDate(_ date: Date, timeZone: TimeZone = .current) -> String {
    lock.lock()
    defer { lock.unlock() }
    if mailReferenceFormatter.timeZone != timeZone {
      mailReferenceFormatter.timeZone = timeZone
    }
    return mailReferenceFormatter.string(from: date)
  }

  /// 规范化校验 yyyy-MM-dd 日期前缀。
  public static func normalizeISODate(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard trimmed.utf8.count >= 10 else { return nil }
    let prefix10 = String(trimmed.prefix(10))
    let range = NSRange(prefix10.startIndex..<prefix10.endIndex, in: prefix10)
    guard isoDateRegex.firstMatch(in: prefix10, range: range) != nil else {
      return nil
    }
    return prefix10
  }

  /// 规范化校验 24 小时制 HH:mm（兼容 H:mm 自动补前导 0）。
  public static func normalizeTimeHHMM(_ raw: String?) -> String? {
    guard let raw else { return nil }
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let prefix5 = String(trimmed.prefix(5))
    let range5 = NSRange(prefix5.startIndex..<prefix5.endIndex, in: prefix5)
    if hhmmRegex.firstMatch(in: prefix5, range: range5) != nil {
      return prefix5
    }
    let fullRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
    if singleHourHHMMRegex.firstMatch(in: trimmed, range: fullRange) != nil {
      return "0" + trimmed
    }
    return nil
  }
}

/// 安全的 UTF-8 字符边界截断与无损二分拆分工具。
public enum UTF8TextLimiter {
  /// 按完整 Character 边界提取不超过 maxUTF8Bytes 的前缀，绝不产生半截多字节 UTF-8 或 \u{FFFD}。
  public static func prefixCharacters(_ text: String, maxUTF8Bytes: Int) -> String {
    guard maxUTF8Bytes > 0 else { return "" }
    if text.utf8.count <= maxUTF8Bytes { return text }
    var result = String()
    result.reserveCapacity(min(text.count, maxUTF8Bytes))
    var used = 0
    for ch in text {
      let count = ch.utf8.count
      if used + count > maxUTF8Bytes { break }
      result.append(ch)
      used += count
    }
    return result
  }

  /// 按 UTF-8 字节上限截断并附加尾缀（若上限不足以容纳尾缀则仅保留安全字符前缀）。
  public static func truncate(_ text: String, maxUTF8Bytes: Int, suffix: String) -> String {
    guard maxUTF8Bytes > 0 else { return "" }
    guard text.utf8.count > maxUTF8Bytes else { return text }
    let suffixBytes = suffix.utf8.count
    guard maxUTF8Bytes > suffixBytes else {
      return prefixCharacters(text, maxUTF8Bytes: maxUTF8Bytes)
    }
    let bodyBudget = maxUTF8Bytes - suffixBytes
    var prefix = prefixCharacters(text, maxUTF8Bytes: bodyBudget)
    while let last = prefix.last, last == " " || last == "\t" || last == "\n" {
      prefix.removeLast()
    }
    return prefix + suffix
  }

  /// 将超长文本按 Character（或极端单组合字符按 Unicode.Scalar）无损一分为二，拼接后与原文逐字节一致。
  public static func splitInHalfLosslessly(_ text: String) -> (left: String, right: String)? {
    if text.count > 1 {
      let middle = text.index(text.startIndex, offsetBy: text.count / 2)
      return (String(text[..<middle]), String(text[middle...]))
    }
    if text.unicodeScalars.count > 1 {
      let scalars = text.unicodeScalars
      let middle = scalars.index(scalars.startIndex, offsetBy: scalars.count / 2)
      return (String(scalars[..<middle]), String(scalars[middle...]))
    }
    return nil
  }
}

/// 严格 JSON 字典读取辅助，防止 Objective-C `__NSCFBoolean` 被桥接为 `NSNumber(1/0)` 造成身份或数值混淆。
enum JSONObjectReader {
  static func isBoolean(_ number: NSNumber) -> Bool {
    CFGetTypeID(number) == CFBooleanGetTypeID()
  }

  static func nonBoolString(_ value: Any?) -> String {
    if let string = value as? String { return string }
    if let number = value as? NSNumber, !isBoolean(number) { return number.stringValue }
    return ""
  }

  static func strictInt(_ value: Any?) -> Int? {
    if let number = value as? NSNumber, !isBoolean(number) {
      return Int(number.stringValue)
    }
    if let string = value as? String {
      return Int(string)
    }
    return nil
  }

  static func strictDouble(_ value: Any?) -> Double? {
    if let number = value as? NSNumber, !isBoolean(number) {
      let value = number.doubleValue
      return value.isFinite ? value : nil
    }
    if let string = value as? String, let value = Double(string), value.isFinite {
      return value
    }
    return nil
  }
}
