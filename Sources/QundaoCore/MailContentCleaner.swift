import Foundation

public enum MailContentCleaner {
  public static let truncationSuffix = "\n...[正文过长已按预算截断]"
  private static let shortReplyCharacterThreshold = 20
  private static let shortReplyQuotedContextBytes = 1_200

  public static func clean(_ raw: String, maxUTF8Bytes: Int = 12_000) -> String {
    guard maxUTF8Bytes > 0 else { return "" }

    // 1. 统一换行符并清理仅含空白字符的空行
    let normalizedNewlines = raw
      .replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let rawLines = normalizedNewlines.components(separatedBy: "\n").map { line -> String in
      let trimmedRight = line.replacingOccurrences(of: "[ \\t]+$", with: "", options: .regularExpression)
      return trimmedRight
    }

    // 2. 裁剪末尾冗长引用回复链；若顶部回复极短则保留首段引用的必要上下文
    let quoteTrimmed = trimQuotedReplyChain(lines: rawLines, maxUTF8Bytes: maxUTF8Bytes)

    // 3. 将 3 个及以上连续换行折叠为最多 2 个换行，并去除首尾空白
    let collapsed = collapseBlankLines(quoteTrimmed)
      .trimmingCharacters(in: .whitespacesAndNewlines)

    // 4. 按 UTF-8 字符边界安全截断
    return truncateUTF8(collapsed, maxUTF8Bytes: maxUTF8Bytes)
  }

  private static func collapseBlankLines(_ text: String) -> String {
    text.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
  }

  private static func trimQuotedReplyChain(lines: [String], maxUTF8Bytes: Int) -> String {
    guard let firstDivider = findNextReplyDivider(in: lines, from: 0) else {
      return lines.joined(separator: "\n")
    }

    let primary = lines[0..<firstDivider]
      .joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)

    // 顶部无正文（例如直接转发邮件）：保留首层转发内容，仅裁剪更深层的历史引用链
    if primary.isEmpty {
      let searchStart = min(lines.count, firstDivider + 4)
      if let secondDivider = findNextReplyDivider(in: lines, from: searchStart) {
        let firstBlock = lines[0..<secondDivider].joined(separator: "\n")
        if firstBlock.trimmingCharacters(in: .whitespacesAndNewlines).count >= shortReplyCharacterThreshold {
          return firstBlock
        }
      }
      return lines.joined(separator: "\n")
    }

    // 顶部正文已经具备完整语义：直接裁掉后续历史引用链
    if primary.count >= shortReplyCharacterThreshold {
      return primary
    }

    // 顶部回复较短（如“请帮忙跟进”）：保留紧邻的一层引用上下文，裁掉更深层嵌套与超长尾巴
    let searchStart = min(lines.count, firstDivider + 4)
    let endIndex = findNextReplyDivider(in: lines, from: searchStart) ?? lines.count
    let immediateQuote = lines[firstDivider..<endIndex]
      .joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let contextBudget = min(shortReplyQuotedContextBytes, max(256, maxUTF8Bytes / 2))
    let boundedQuote = prefixUTF8Characters(immediateQuote, maxBytes: contextBudget)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if boundedQuote.isEmpty {
      return primary
    }
    return "\(primary)\n\n\(boundedQuote)"
  }

  private static func findNextReplyDivider(in lines: [String], from startIndex: Int) -> Int? {
    guard startIndex < lines.count else { return nil }
    for idx in startIndex..<lines.count {
      if isReplyDivider(lines: lines, at: idx) {
        return idx
      }
    }
    return nil
  }

  private static func isReplyDivider(lines: [String], at index: Int) -> Bool {
    let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return false }

    // -----Original Message----- / ----- 原始邮件 -----
    if trimmed.range(
      of: #"^-{2,}\s*(?:Original Message|原始邮件|Forwarded message|转发的邮件)\s*-{2,}$"#,
      options: [.regularExpression, .caseInsensitive]
    ) != nil {
      return true
    }

    // 中文客户端引用头：发件人: / 发件人：
    if trimmed.range(of: #"^发件人\s*[:：]\s*\S+"#, options: .regularExpression) != nil {
      return true
    }

    // 英文客户端引用头：From: ... 且紧随 Sent:/Date:/To:/Subject:
    if trimmed.range(of: #"^From\s*:\s*\S+"#, options: [.regularExpression, .caseInsensitive]) != nil {
      let lookaheadEnd = min(lines.count, index + 5)
      let hasHeaderFollowup = lines[(index + 1)..<lookaheadEnd].contains { next in
        let t = next.trimmingCharacters(in: .whitespaces)
        return t.range(
          of: #"^(?:Sent|Date|To|Cc|Subject|发送时间|日期|收件人|主题)\s*[:：]"#,
          options: [.regularExpression, .caseInsensitive]
        ) != nil
      }
      if hasHeaderFollowup {
        return true
      }
    }

    // Apple Mail / Gmail 单行或跨两行引用头：On ... wrote: / 在 ... 写道：
    if trimmed.range(of: #"^On\s+.+\bwrote\s*:$"#, options: [.regularExpression, .caseInsensitive]) != nil {
      return true
    }
    if trimmed.hasPrefix("On ") || trimmed.hasPrefix("on "), index + 1 < lines.count {
      let nextTrimmed = lines[index + 1].trimmingCharacters(in: .whitespaces)
      if nextTrimmed.range(of: #"^.+\bwrote\s*:$"#, options: [.regularExpression, .caseInsensitive]) != nil {
        return true
      }
    }
    if trimmed.range(of: #"^在\s*.+写道\s*[:：]$"#, options: .regularExpression) != nil {
      return true
    }

    return false
  }

  private static func truncateUTF8(_ text: String, maxUTF8Bytes: Int) -> String {
    guard text.utf8.count > maxUTF8Bytes else { return text }
    let suffixBytes = truncationSuffix.utf8.count
    guard maxUTF8Bytes > suffixBytes else {
      return prefixUTF8Characters(text, maxBytes: maxUTF8Bytes)
    }
    let bodyBudget = maxUTF8Bytes - suffixBytes
    let prefix = prefixUTF8Characters(text, maxBytes: bodyBudget)
      .replacingOccurrences(of: "[ \\t\\n]+$", with: "", options: .regularExpression)
    return prefix + truncationSuffix
  }

  private static func prefixUTF8Characters(_ text: String, maxBytes: Int) -> String {
    guard maxBytes > 0 else { return "" }
    if text.utf8.count <= maxBytes { return text }
    var result = String()
    result.reserveCapacity(min(text.count, maxBytes))
    var used = 0
    for ch in text {
      let count = ch.utf8.count
      if used + count > maxBytes { break }
      result.append(ch)
      used += count
    }
    return result
  }
}
