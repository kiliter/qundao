import Foundation
import NaturalLanguage

/// 只用系统本地嵌入做候选筛选；最终相关性仍由 CPA 结合原文核对。
/// 采用进程级惰性单例共享词向量模型，并按 `keywords` 缓存分词结果，消除每条消息重复构建词表开销。
final class SemanticFilter: @unchecked Sendable {
  private static let sharedEmbedding: NLEmbedding? = NLEmbedding.wordEmbedding(for: .simplifiedChinese)

  private let lock = NSLock()
  private var cachedKeywords: [String] = []
  private var cachedTopics: Set<String> = []
  private var hasCachedTopics = false

  var available: Bool { Self.sharedEmbedding != nil }

  func matches(_ text: String, keywords: [String]) -> Bool {
    guard !keywords.isEmpty, !text.isEmpty, let embedding = Self.sharedEmbedding else {
      return false
    }

    let topics = resolvedTopics(for: keywords, embedding: embedding)
    guard !topics.isEmpty else { return false }

    let sample = String(text.prefix(1000))
    let tokenizer = NLTokenizer(unit: .word)
    tokenizer.string = sample
    tokenizer.setLanguage(.simplifiedChinese)

    var words: [String] = []
    words.reserveCapacity(32)
    tokenizer.enumerateTokens(in: sample.startIndex..<sample.endIndex) { range, _ in
      let word = String(sample[range])
      if word.count > 1, embedding.contains(word) {
        words.append(word)
      }
      return words.count < 60
    }
    guard !words.isEmpty else { return false }

    for keyword in topics {
      for word in words where embedding.distance(between: keyword, and: word, distanceType: .cosine) < 0.35 {
        return true
      }
    }
    return false
  }

  private func resolvedTopics(for keywords: [String], embedding: NLEmbedding) -> Set<String> {
    lock.lock()
    if hasCachedTopics && cachedKeywords == keywords {
      let hit = cachedTopics
      lock.unlock()
      return hit
    }
    lock.unlock()

    var topics = Set(keywords.filter { embedding.contains($0) })
    let joined = keywords.joined(separator: " ")
    if !joined.isEmpty {
      let topicTokenizer = NLTokenizer(unit: .word)
      topicTokenizer.string = joined
      topicTokenizer.setLanguage(.simplifiedChinese)
      topicTokenizer.enumerateTokens(in: joined.startIndex..<joined.endIndex) { range, _ in
        let term = String(joined[range])
        if term.count > 1, embedding.contains(term) {
          topics.insert(term)
        }
        return topics.count < 60
      }
    }

    lock.lock()
    cachedKeywords = keywords
    cachedTopics = topics
    hasCachedTopics = true
    lock.unlock()
    return topics
  }
}
