import Foundation

/// 分段和汇总都使用同一实际序列化格式计算预算，日志记录的也是这份模型输入。
public struct SummaryModelInput: Sendable {
  public let messages: [Message]
  public let notes: [String]
  public let names: [String]
  public let keywords: [String]
  public let selfID: String
  public let stage: String
  public let referenceDate: Date

  public init(
    messages: [Message] = [],
    notes: [String] = [],
    names: [String],
    keywords: [String],
    selfID: String,
    stage: String,
    referenceDate: Date = Date()
  ) {
    self.messages = messages
    self.notes = notes
    self.names = names
    self.keywords = keywords
    self.selfID = selfID
    self.stage = stage
    self.referenceDate = referenceDate
  }

  public func encoded() throws -> Data {
    try JSONSerialization.data(
      withJSONObject: [
        "阶段": stage,
        "参考时间": QundaoFormatters.formatSummaryReferenceDate(referenceDate),
        "我的账号": selfID,
        "我的称呼": names,
        "关注事项": keywords,
        "未读消息": messages.map {
          [
            "id": $0.id,
            "sender_id": $0.senderID,
            "sender": $0.sender,
            "text": $0.text,
            "time": $0.timestamp,
            "mentions": $0.mentions,
          ] as [String: Any]
        },
        "分段整理": notes,
      ],
      options: [.sortedKeys]
    )
  }
}

public struct SnapshotSummarizer: Sendable {
  fileprivate static let sortedEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return encoder
  }()
  fileprivate static let plainEncoder = JSONEncoder()

  public let budget: Int
  public let names: [String]
  public let keywords: [String]
  public let selfID: String

  public init(budget: Int, names: [String], keywords: [String], selfID: String) {
    self.budget = budget
    self.names = names
    self.keywords = keywords
    self.selfID = selfID
  }

  private func input(
    _ messages: [Message] = [],
    notes: [String] = [],
    stage: String,
    referenceDate: Date
  ) -> SummaryModelInput {
    SummaryModelInput(
      messages: messages,
      notes: notes,
      names: names,
      keywords: keywords,
      selfID: selfID,
      stage: stage,
      referenceDate: referenceDate
    )
  }

  private static func worstCaseEscapedJSONStringBytes(_ text: String) -> Int {
    var extra = 0
    for byte in text.utf8 {
      if byte < 0x20 || byte == 0x22 || byte == 0x5C || byte == 0x7F {
        extra += 5
      }
    }
    return text.utf8.count + extra + 8
  }

  private static func messageUpperBoundBytes(_ msg: Message) -> Int {
    let mentionsBytes = msg.mentions.reduce(0) { $0 + worstCaseEscapedJSONStringBytes($1) + 2 }
    return worstCaseEscapedJSONStringBytes(msg.id)
      + worstCaseEscapedJSONStringBytes(msg.senderID)
      + worstCaseEscapedJSONStringBytes(msg.sender)
      + worstCaseEscapedJSONStringBytes(msg.text)
      + mentionsBytes
      + 112
  }

  public func run(
    _ messages: [Message],
    request: (SummaryModelInput, Set<String>) async throws -> AIResult
  ) async throws -> AIResult {
    guard !messages.isEmpty else { throw AppFailure.message("不能摘要空的未读快照") }
    // 固定同一次快照全流程的参考时间，避免跨分钟分段时不同片段参考时间不一致。
    let capturedReferenceDate = Date()
    let ids = Set(messages.map(\.id))
    let whole = input(messages, stage: "完整未读摘要", referenceDate: capturedReferenceDate)
    if try whole.encoded().count <= budget {
      let result = try await request(whole, ids)
      try result.validate(allowedIDs: ids)
      try Task.checkCancellation()
      return result
    }

    // 长消息按字符边界拆分，ID 保持原消息身份；不丢字符、不排除旧未读。
    let mapStage = "未读片段整理"
    let mapOverhead = try input([], stage: mapStage, referenceDate: capturedReferenceDate).encoded().count
    guard mapOverhead < budget else {
      throw AppFailure.message("模型预算不足以容纳消息元数据或用户配置")
    }
    let safeFastLimit = max(0, budget - 256)

    var fragments: [(message: Message, upperDelta: Int)] = []
    fragments.reserveCapacity(messages.count)

    func split(_ message: Message) throws {
      let upper = Self.messageUpperBoundBytes(message)
      if try (mapOverhead + upper <= safeFastLimit
        || input([message], stage: mapStage, referenceDate: capturedReferenceDate).encoded().count <= budget) {
        fragments.append((message, upper))
        return
      }
      guard let (leftText, rightText) = UTF8TextLimiter.splitInHalfLosslessly(message.text) else {
        throw AppFailure.message("模型预算不足以容纳消息元数据或用户配置")
      }
      var left = message
      var right = message
      left.text = leftText
      right.text = rightText
      try split(left)
      try split(right)
    }
    for message in messages {
      try split(message)
    }

    var batches: [[Message]] = []
    var batch: [Message] = []
    var estimatedBytes = mapOverhead
    for (fragment, upperDelta) in fragments {
      if batch.isEmpty {
        batch.append(fragment)
        estimatedBytes = mapOverhead + upperDelta
        continue
      }
      // 保守上界远离预算上限时 O(1) 入批；接近预算边界时执行精确 encoded().count 校验，100% 保证不超预算。
      if estimatedBytes + upperDelta <= safeFastLimit {
        batch.append(fragment)
        estimatedBytes += upperDelta
      } else {
        let candidate = batch + [fragment]
        let exact = try input(candidate, stage: mapStage, referenceDate: capturedReferenceDate).encoded().count
        if exact <= budget {
          batch = candidate
          estimatedBytes = exact
        } else {
          batches.append(batch)
          batch = [fragment]
          estimatedBytes = mapOverhead + upperDelta
        }
      }
    }
    if !batch.isEmpty { batches.append(batch) }

    var results: [AIResult] = []
    results.reserveCapacity(batches.count)
    for batch in batches {
      try Task.checkCancellation()
      let batchIDs = Set(batch.map(\.id))
      let result = try await request(
        input(batch, stage: mapStage, referenceDate: capturedReferenceDate),
        batchIDs
      )
      try result.validate(allowedIDs: batchIDs)
      results.append(result)
    }

    // 所有分段均完成后才汇总；极长中间输出也要完整分片送入下一层，绝不 prefix 截断。
    for level in 1...12 {
      try Task.checkCancellation()
      let stage = "完整快照汇总第\(level)层"
      let notes = try results.map(SummaryNote.init)
      let whole = input(notes: notes.map(\.text), stage: stage, referenceDate: capturedReferenceDate)
      let finalInput: SummaryModelInput?
      if try whole.encoded().count <= budget {
        finalInput = whole
      } else {
        finalInput = try indexedFinalInput(results, stage: stage, referenceDate: capturedReferenceDate)
      }
      if let finalInput {
        let references = Set(notes.flatMap(\.referenceIDs))
        let result = try await request(finalInput, references)
        try result.validate(allowedIDs: references)
        try Task.checkCancellation()
        return result
      }

      var pieces: [(note: SummaryNote, upperDelta: Int)] = []
      let overhead = try input(notes: [], stage: stage, referenceDate: capturedReferenceDate).encoded().count
      let target = overhead + (budget - overhead) / 2
      let safeNoteTarget = max(0, target - 128)

      func splitNote(_ note: SummaryNote) throws {
        let upper = Self.worstCaseEscapedJSONStringBytes(note.text) + 16
        // 每片至多使用半个净预算，使下一层有空间合并多个片段。
        if try (overhead + upper <= safeNoteTarget
          || input(notes: [note.text], stage: stage, referenceDate: capturedReferenceDate).encoded().count <= target) {
          pieces.append((note, upper))
          return
        }
        let left: SummaryNote
        let right: SummaryNote
        do {
          (left, right) = try note.split()
        } catch {
          // 一条完整 ID 可能超过半预算，仍允许它占用本层完整预算。
          if try input(notes: [note.text], stage: stage, referenceDate: capturedReferenceDate).encoded().count <= budget {
            pieces.append((note, upper))
            return
          }
          throw error
        }
        try splitNote(left)
        try splitNote(right)
      }
      for note in notes {
        try splitNote(note)
      }

      var groups: [[SummaryNote]] = []
      var current: [SummaryNote] = []
      var estimatedNoteBytes = overhead
      for (piece, upperDelta) in pieces {
        if current.isEmpty {
          current.append(piece)
          estimatedNoteBytes = overhead + upperDelta
          continue
        }
        if estimatedNoteBytes + upperDelta <= safeFastLimit {
          current.append(piece)
          estimatedNoteBytes += upperDelta
        } else {
          let candidate = current + [piece]
          let exact = try input(
            notes: candidate.map(\.text),
            stage: stage,
            referenceDate: capturedReferenceDate
          ).encoded().count
          if exact <= budget {
            current = candidate
            estimatedNoteBytes = exact
          } else {
            groups.append(current)
            current = [piece]
            estimatedNoteBytes = overhead + upperDelta
          }
        }
      }
      if !current.isEmpty { groups.append(current) }

      var next: [AIResult] = []
      next.reserveCapacity(groups.count)
      for group in groups {
        try Task.checkCancellation()
        let references = Set(group.flatMap(\.referenceIDs))
        let result = try await request(
          input(notes: group.map(\.text), stage: stage, referenceDate: capturedReferenceDate),
          references
        )
        try result.validate(allowedIDs: references)
        next.append(result)
      }
      // 完整内容逐条相同才判定无进展；字节数相同不代表内容相同。
      if next == results { break }
      results = next
    }
    throw AppFailure.message("分段汇总未能在预算内收敛，保留任务与成功标记等待重试")
  }

  /// 仅尝试完整汇总：把重复 evidenceIDs 的原值集中写一次，每条整理按下标保留其引用顺序。
  /// 所有原文摘要、判断与原始 ID 同批可见；若仍超预算则继续原来的完整分片流程。
  func indexedFinalInput(
    _ results: [AIResult],
    stage: String,
    referenceDate: Date = Date()
  ) throws -> SummaryModelInput? {
    var ids: [String] = []
    var indices: [String: Int] = [:]
    var repeated = false
    var notes: [String] = []
    var minimumBytes = 0

    func encode(_ object: Any) throws -> String {
      String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    for result in results {
      minimumBytes += result.summary.utf8.count + result.relevanceReason.utf8.count
      if minimumBytes > budget { return nil }
      let refs = result.evidenceIDs.map { id -> Int in
        if let index = indices[id] {
          repeated = true
          return index
        }
        let index = ids.count
        ids.append(id)
        indices[id] = index
        minimumBytes += id.utf8.count
        return index
      }
      if minimumBytes > budget { return nil }
      // 从完整结果替换引用字段，保留判断及今后可能新增的业务字段。
      guard var row = try JSONSerialization.jsonObject(with: Self.plainEncoder.encode(result)) as? [String: Any] else {
        return nil
      }
      row.removeValue(forKey: "evidenceIDs")
      row["证据下标"] = refs
      notes.append(try encode(row))
    }
    guard repeated else { return nil }
    let legend = try encode(["原始消息ID表（下标从0开始）": ids])
    let candidate = input(notes: [legend] + notes, stage: stage, referenceDate: referenceDate)
    return try candidate.encoded().count <= budget ? candidate : nil
  }
}

/// 引用随实际传入的整理文本流转，不能借用同一快照内尚未传入的其他消息。
private struct SummaryNote {
  let text: String
  /// 按原始 ID 升序排列的稳定引用 token 列表，避免 Dictionary 无序遍历导致切片边界不确定。
  private let orderedReferenceTokens: [(id: String, token: String)]

  var referenceIDs: Set<String> {
    Set(orderedReferenceTokens.map(\.id))
  }

  init(_ result: AIResult) throws {
    // 稳定切片边界，不依赖进程内的键遍历顺序。
    text = String(decoding: try SnapshotSummarizer.sortedEncoder.encode(result), as: UTF8.self)
    let sortedIDs = Set(result.evidenceIDs + result.judgements.map(\.messageID)).sorted()
    orderedReferenceTokens = try sortedIDs.map { id in
      (id, String(decoding: try SnapshotSummarizer.plainEncoder.encode(id), as: UTF8.self))
    }
  }

  private init(text: String, orderedReferenceTokens: [(id: String, token: String)]) {
    self.text = text
    self.orderedReferenceTokens = orderedReferenceTokens.filter { text.contains($0.token) }
  }

  func split() throws -> (SummaryNote, SummaryNote) {
    let scalars = text.unicodeScalars
    guard scalars.count > 1 else { throw AppFailure.message("模型预算无法容纳汇总输入") }
    var middle = scalars.index(scalars.startIndex, offsetBy: scalars.count / 2)

    // 预收集全部引用 token 的出现区间，确保移动 middle 后复核不会误入任何其它引用 token 内部。
    var protectedRanges: [Range<String.Index>] = []
    for entry in orderedReferenceTokens {
      var start = text.startIndex
      while let range = text.range(of: entry.token, range: start..<text.endIndex) {
        protectedRanges.append(range)
        start = range.upperBound
      }
    }
    protectedRanges.sort { $0.lowerBound < $1.lowerBound }

    for _ in 0..<max(1, protectedRanges.count + 1) {
      var adjusted = false
      for range in protectedRanges where range.lowerBound < middle && middle < range.upperBound {
        middle = range.lowerBound == text.startIndex ? range.upperBound : range.lowerBound
        adjusted = true
        break
      }
      if !adjusted { break }
    }

    guard middle > text.startIndex, middle < text.endIndex else {
      throw AppFailure.message("模型预算无法容纳完整证据消息 ID")
    }
    return (
      SummaryNote(text: String(scalars[..<middle]), orderedReferenceTokens: orderedReferenceTokens),
      SummaryNote(text: String(scalars[middle...]), orderedReferenceTokens: orderedReferenceTokens)
    )
  }
}

extension AIResult {
  public func validate(allowedIDs: Set<String>) throws {
    guard !summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !relevant || !evidenceIDs.isEmpty,
          evidenceIDs.allSatisfy({ allowedIDs.contains($0) }),
          relevant || !judgements.contains(where: { $0.needsResponse }),
          judgements.allSatisfy({
            allowedIDs.contains($0.messageID) && ["high", "medium", "low"].contains($0.confidence)
          }) else {
      throw AppFailure.message("模型输出格式或证据引用无效，未推进成功标记")
    }
  }
}
