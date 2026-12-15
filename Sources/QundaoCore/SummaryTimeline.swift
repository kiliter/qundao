import Foundation

extension Digest {
  /// 排序使用实际参与摘要的消息时间，不能让模型耗时改变群聊顺序。直接按整数时间戳比较避免分配临时 `[Date]` 数组。
  public var messageDate: Date {
    evidence.max(by: { $0.timestamp < $1.timestamp })?.date ?? date
  }
}

public struct SummaryThread: Identifiable, Equatable, Sendable {
  public let id: String
  public let digests: [Digest]
  public let unread: Int?
  public let messageDate: Date

  public init(id: String, digests: [Digest], unread: Int?, messageDate: Date) {
    self.id = id
    self.digests = digests
    self.unread = unread
    self.messageDate = messageDate
  }
}

public enum SummaryTimeline {
  public static func threads(
    digests: [Digest],
    groups: [ChatGroup],
    account: String,
    onlyRelated: Bool = false
  ) -> [SummaryThread] {
    let scoped = digests.filter { $0.accountID == account && (!onlyRelated || $0.related) }
    guard !scoped.isEmpty else { return [] }
    let groupIndex = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    return Dictionary(grouping: scoped, by: \.groupID).map { id, values in
      // messageDate 需遍历证据，先算一次再排序，避免比较器中重复计算。
      let ordered = values.map { ($0, $0.messageDate) }.sorted {
        if $0.1 != $1.1 { return $0.1 > $1.1 }
        if $0.0.date != $1.0.date { return $0.0.date > $1.0.date }
        return $0.0.id.uuidString < $1.0.id.uuidString
      }.map(\.0)
      let group = groupIndex[id]
      let latestUnread = (group?.unread ?? 0) > 0 ? group?.lastActivityTimestamp : nil
      return SummaryThread(
        id: id,
        digests: ordered,
        unread: group?.unread,
        messageDate: latestUnread.map { Date(timeIntervalSince1970: Double($0) / 1000) }
          ?? ordered[0].messageDate
      )
    }.sorted {
      let leftUnread = ($0.unread ?? 0) > 0
      let rightUnread = ($1.unread ?? 0) > 0
      if leftUnread != rightUnread { return leftUnread }
      return $0.messageDate == $1.messageDate ? $0.id < $1.id : $0.messageDate > $1.messageDate
    }
  }
}

/// 点击时固定摘要与并入提醒的范围；后续动画或异步处理不能扩大已阅范围。
public struct ReadingSelection: Equatable, Sendable {
  public let account: String
  public let digestIDs: Set<UUID>
  public let attentionIDs: Set<String>

  public init(entries: [AttentionEntry], attentions: [Attention], account: String) {
    self.account = account
    var digestIDs: Set<UUID> = []
    var attentionIDs: Set<String> = []
    var coveredKeysByGroup: [String: Set<String>] = [:]

    for entry in entries {
      switch entry {
      case .summary(let digest) where digest.accountID == account:
        digestIDs.insert(digest.id)
        if !digest.evidence.isEmpty {
          var groupSet = coveredKeysByGroup[digest.groupID] ?? Set<String>()
          for message in digest.evidence {
            groupSet.insert(message.key)
          }
          coveredKeysByGroup[digest.groupID] = groupSet
        }
      case .response(let attention) where attention.message.accountID == account:
        attentionIDs.insert(attention.id)
      default:
        break
      }
    }

    // 单趟扫描 attentions（将原先 O(D * A) 双重循环降为 O(E + A)）；
    // 稍后提醒（status != "pending"）并未进入待阅卡片，批量已阅不能取消它的提醒时间。
    if !coveredKeysByGroup.isEmpty {
      for attention in attentions where attention.status == "pending" && attention.message.accountID == account {
        if coveredKeysByGroup[attention.message.groupID]?.contains(attention.message.key) == true {
          attentionIDs.insert(attention.id)
        }
      }
    }

    self.digestIDs = digestIDs
    self.attentionIDs = attentionIDs
  }
}

extension AppSnapshot {
  /// 只更新调用时指定的本地记录。账号、摘要成功标记和 Alpha 未读数保持独立。
  public mutating func markViewed(
    account: String,
    digestIDs: Set<UUID> = [],
    attentionIDs: Set<String> = [],
    now: Date = Date()
  ) {
    if !digestIDs.isEmpty {
      for index in digests.indices where digests[index].accountID == account && digestIDs.contains(digests[index].id) {
        if digests[index].attentionReadAt == nil { digests[index].attentionReadAt = now }
      }
    }
    if !attentionIDs.isEmpty {
      for index in attentions.indices where attentions[index].message.accountID == account && attentionIDs.contains(attentions[index].id) {
        attentions[index].status = "done"
        attentions[index].remindAt = nil
      }
    }
  }
}
