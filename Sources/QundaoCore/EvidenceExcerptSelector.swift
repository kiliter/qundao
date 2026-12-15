import Foundation

/// 统一挑选群聊摘要/关注消息的关键原文证据并执行单行清洗截断，供微信转备忘与手表桥接共同复用。
public enum EvidenceExcerptSelector {
  /// 按时间升序（同时间戳按 ID 字典序）排列消息。
  public static func sortChronologically(_ messages: [Message]) -> [Message] {
    guard messages.count > 1 else { return messages }
    return messages.sorted { lhs, rhs in
      lhs.timestamp == rhs.timestamp ? lhs.id < rhs.id : lhs.timestamp < rhs.timestamp
    }
  }

  /// 从证据池中挑选最具代表性的最多 `limit` 条消息，结果保持时间升序：
  /// 1. 若提供 `prioritizedMessages`（如已按紧急度排好序的命中提醒消息），优先按顺序去重纳入；
  /// 2. 否则若提供 `highlightedIDs`，优先纳入命中的证据消息；
  /// 3. 不足 `limit` 条时，从最新消息向前补齐，最后统一按时间正序返回。
  public static func selectMessages(
    from messages: [Message],
    prioritizedMessages: [Message] = [],
    highlightedIDs: Set<String> = [],
    limit: Int
  ) -> [Message] {
    guard limit > 0 else { return [] }
    let sortedAll = sortChronologically(messages)
    if prioritizedMessages.isEmpty && highlightedIDs.isEmpty {
      return Array(sortedAll.suffix(limit))
    }

    var chosen: [Message] = []
    chosen.reserveCapacity(min(limit, max(messages.count, prioritizedMessages.count)))
    var seenKeys: Set<String> = []

    if !prioritizedMessages.isEmpty {
      for msg in prioritizedMessages where chosen.count < limit {
        if seenKeys.insert(msg.key).inserted {
          chosen.append(msg)
        }
      }
    } else if !highlightedIDs.isEmpty {
      for msg in sortedAll where highlightedIDs.contains(msg.id) && chosen.count < limit {
        if seenKeys.insert(msg.key).inserted {
          chosen.append(msg)
        }
      }
    }

    if chosen.count < limit {
      for msg in sortedAll.reversed() where chosen.count < limit {
        if seenKeys.insert(msg.key).inserted {
          chosen.append(msg)
        }
      }
    }

    return sortChronologically(chosen)
  }

  /// 将多行文本折叠为单行并按字符上限截断。
  /// - Parameters:
  ///   - includeEllipsisInLimit: 为 `true` 时截断后总字符数不超过 `maxChars`（适配手表窄屏协议）；为 `false` 时保留前 `maxChars` 个字符再追加 `…`。
  public static func cleanSingleLineText(
    _ raw: String,
    maxChars: Int,
    includeEllipsisInLimit: Bool = false
  ) -> String {
    guard maxChars > 0 else { return "" }
    let normalized: String
    if raw.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D }) {
      normalized = raw
        .replacingOccurrences(of: "\r\n", with: " ")
        .replacingOccurrences(of: "\n", with: " ")
        .replacingOccurrences(of: "\r", with: " ")
    } else {
      normalized = raw
    }
    let collapsed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
    if collapsed.count <= maxChars {
      return collapsed
    }
    let keepCount = includeEllipsisInLimit ? max(1, maxChars - 1) : maxChars
    let endIdx = collapsed.index(collapsed.startIndex, offsetBy: keepCount)
    return String(collapsed[..<endIdx]) + "…"
  }

  /// 生成形如 `发送人：正文…` 的精简原文行数组（过滤空白消息）。
  public static func formatEvidenceLines(
    from messages: [Message],
    highlightedIDs: Set<String> = [],
    maxBodyChars: Int = 120,
    limit: Int = 5
  ) -> [String] {
    guard !messages.isEmpty, limit > 0 else { return [] }
    let selected = selectMessages(
      from: messages,
      highlightedIDs: highlightedIDs,
      limit: limit
    )
    return selected.compactMap { msg in
      let cleanBody = cleanSingleLineText(msg.text, maxChars: maxBodyChars, includeEllipsisInLimit: false)
      guard !cleanBody.isEmpty else { return nil }
      let sender = msg.sender.trimmingCharacters(in: .whitespacesAndNewlines)
      return sender.isEmpty ? cleanBody : "\(sender)：\(cleanBody)"
    }
  }
}
