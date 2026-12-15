import Foundation

public enum RuleMatch: Equatable, Sendable {
  case definite(String)
  case candidate(String)
  case none
}

public enum RuleEngine {
  private static let broadcastIDs: Set<String> = [
    "notify@all", "@all", "all", "@everyone", "everyone", "所有人", "@所有人",
  ]

  private static let broadcastTextRegex: NSRegularExpression = {
    try! NSRegularExpression(
      pattern: "(?<![A-Za-z0-9_@＠])[@＠](?:所有人|全体成员|全体|全员|大家|all|everyone|here)(?![A-Za-z0-9_]|\\.[A-Za-z])",
      options: [.caseInsensitive]
    )
  }()

  private static let explicitMentionStripRegex: NSRegularExpression = {
    try! NSRegularExpression(pattern: "[@＠][^\\s\\p{P}\\u2005]+")
  }()

  private static let requestActionHints = [
    "找", "请", "麻烦", "帮忙", "确认", "看看", "回复", "在吗", "在不在",
  ]

  public static func classify(
    _ message: Message,
    selfID: String,
    names: [String],
    keywords: [String]
  ) -> RuleMatch {
    if !selfID.isEmpty && message.senderID == selfID { return .none }
    if !selfID.isEmpty && message.mentions.contains(selfID) {
      return .definite("消息结构中明确 @ 你")
    }
    if message.mentions.contains(where: { broadcastIDs.contains($0.lowercased()) }) {
      return .definite("群体提醒：消息结构中 @所有人，包含你")
    }

    let text = message.text
    if !text.isEmpty {
      let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
      if (text.contains("@") || text.contains("＠")),
         broadcastTextRegex.firstMatch(in: text, range: fullRange) != nil {
        return .definite("群体提醒：文字 @所有人 / @all，包含你；按文本匹配")
      }

      // 惰性构造剥离显式 @ 对象后的正文：99% 不含用户称呼的消息直接短路跳过正则替换与动态编译。
      var cachedProse: String?
      func proseText() -> String {
        if let cachedProse { return cachedProse }
        let stripped = explicitMentionStripRegex.stringByReplacingMatches(
          in: text,
          range: fullRange,
          withTemplate: " "
        )
        cachedProse = stripped
        return stripped
      }

      for name in names where !name.trimmingCharacters(in: .whitespaces).isEmpty {
        // 无论是 @name、句首点名请求还是普通正文提及，原文 text 均必包含 name。
        guard text.localizedCaseInsensitiveContains(name) else { continue }

        // 直接命中文本时注明依据；边界匹配避免把“小张三”当作“小张”。
        let escaped = NSRegularExpression.escapedPattern(for: name)
        if (text.contains("@") || text.contains("＠")),
           text.range(
             of: "[@＠]" + escaped + "(?=$|[\\s\\p{P}\\u2005])",
             options: [.regularExpression, .caseInsensitive]
           ) != nil {
          return .definite("文字明确 @\(name)；按你配置的称呼命中")
        }
        if text.range(
          of: "^(?:找一下|找下|找|请|麻烦)?" + escaped + "(?:[，,、：: \u{2005}]|在吗|在不在|帮忙|麻烦|请)",
          options: .regularExpression
        ) != nil && requestActionHints.contains(where: { text.contains($0) }) {
          return .definite("直接点名称呼并提出请求：\(name)")
        }
        if proseText().localizedCaseInsensitiveContains(name) {
          return .candidate("提到了你的称呼：\(name)")
        }
      }

      for word in keywords where !word.isEmpty && text.localizedCaseInsensitiveContains(word) {
        return .candidate("涉及关注事项：\(word)")
      }
    }
    return .none
  }
}
