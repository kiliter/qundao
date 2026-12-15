import Foundation

public enum MailURLBuilder {
  /// 仅保留 RFC 3986 非保留字符与 `@`，其余字符（含 `<`、`>`、空格、`?`、`#`、`/`、`%`、`+`、`:` 等）全部百分号编码，
  /// 兼容 macOS / iOS 系统 `message://%3C...%3E` 格式并确保 `URL(string:)` 始终构造成功。
  private static let allowedMessageIDCharacters = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~@"
  )

  public static func normalizeMessageID(_ raw: String) -> String {
    var result = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    while result.hasPrefix("<") || result.hasSuffix(">") {
      if result.hasPrefix("<") { result.removeFirst() }
      if result.hasSuffix(">") { result.removeLast() }
      result = result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return result
  }

  public static func buildURLString(messageID: String) -> String {
    let normalized = normalizeMessageID(messageID)
    guard !normalized.isEmpty else { return "" }
    let wrapped = "<\(normalized)>"
    guard let encoded = wrapped.addingPercentEncoding(withAllowedCharacters: allowedMessageIDCharacters) else {
      return ""
    }
    return "message://\(encoded)"
  }

  public static func buildURL(messageID: String) -> URL? {
    let urlString = buildURLString(messageID: messageID)
    guard !urlString.isEmpty else { return nil }
    return URL(string: urlString)
  }

  public static func isMailDeepLink(_ urlString: String) -> Bool {
    urlString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("message://")
  }

  public static func extractMessageID(from urlString: String) -> String? {
    let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isMailDeepLink(trimmed) else { return nil }
    var payload = String(trimmed.dropFirst("message://".count))
    if payload.hasPrefix("/<") || payload.lowercased().hasPrefix("/%3c") {
      while payload.hasPrefix("/") { payload.removeFirst() }
    }
    guard let decoded = payload.removingPercentEncoding else { return nil }
    let normalized = normalizeMessageID(decoded)
    return normalized.isEmpty ? nil : normalized
  }

  /// 将任意 `message://` 字符串标准化为系统可识别的编码 `URL`（处理未编码的 `<`、`>`、空格、`?`、`#` 等字符）。
  public static func parseOrNormalizeMailURL(_ rawURLString: String) -> URL? {
    let trimmed = rawURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    guard isMailDeepLink(trimmed) else { return nil }
    if let direct = URL(string: trimmed), direct.scheme != nil {
      return direct
    }
    if let extracted = extractMessageID(from: trimmed) {
      return buildURL(messageID: extracted)
    }
    let rawPayload = normalizeMessageID(String(trimmed.dropFirst("message://".count)))
    return buildURL(messageID: rawPayload)
  }
}
