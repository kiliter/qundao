import Foundation

public struct UnreadHead: Equatable, Sendable {
  public let count: Int
  public let lastID: String
  public let timestamp: Int64
  public var groupName: String

  public init(count: Int, lastID: String, timestamp: Int64, groupName: String = "") {
    self.count = count
    self.lastID = lastID
    self.timestamp = timestamp
    self.groupName = groupName
  }

  /// 未读边界相等性仅取决于未读条数、末条 ID 与末条毫秒时间戳，不因群名称显示变更误判边界漂移。
  public static func == (lhs: UnreadHead, rhs: UnreadHead) -> Bool {
    lhs.count == rhs.count && lhs.lastID == rhs.lastID && lhs.timestamp == rhs.timestamp
  }
}

public struct UnreadSnapshot: Sendable {
  public let scope: ConversationScope
  public let groupName: String
  public let messages: [Message]
  public let capturedAt: Date

  public init(scope: ConversationScope, groupName: String, messages: [Message], capturedAt: Date = Date()) {
    self.scope = scope
    self.groupName = groupName
    self.messages = messages
    self.capturedAt = capturedAt
  }
}

public struct MessagePage: Sendable {
  public let messages: [Message]
  public let cursor: String?

  public init(messages: [Message], cursor: String?) {
    self.messages = messages
    self.cursor = cursor
  }
}

public protocol UnreadSource {
  func unreadGroup(_ scope: ConversationScope) async throws -> ChatGroup
  func unreadPage(_ scope: ConversationScope, before: Int64?, cursor: String?, limit: Int) async throws -> MessagePage
  /// 批量获取多群未读边界；单群异常封装在对应 Result 中，不影响同批其它群扫描。
  func heads(for scopes: [ConversationScope]) async throws -> [ConversationScope: Result<UnreadHead?, Error>]
}

extension UnreadSource {
  public func heads(for scopes: [ConversationScope]) async throws -> [ConversationScope: Result<UnreadHead?, Error>] {
    guard !scopes.isEmpty else { return [:] }
    let loader = UnreadSnapshotLoader(source: self)
    var results: [ConversationScope: Result<UnreadHead?, Error>] = [:]
    results.reserveCapacity(scopes.count)
    for scope in scopes {
      try Task.checkCancellation()
      do {
        results[scope] = .success(try await loader.head(scope))
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        results[scope] = .failure(error)
      }
    }
    return results
  }
}

/// 快照读取期间未读边界发生变化的专用错误，供调度器区分活跃群边界抖动与模型服务故障。
public struct UnreadBoundaryChangedError: LocalizedError, Sendable {
  public let message: String
  public init(_ message: String) { self.message = message }
  public var errorDescription: String? { message }
}

/// Alpha 暂无原子未读快照接口。以未读数量和末条双重校验固定边界，游标分页读取；
/// 读取期间已读位置或末条变化时重取，不能把部分页提交为成功摘要。
public struct UnreadSnapshotLoader {
  public let source: any UnreadSource
  public init(source: any UnreadSource) { self.source = source }

  public func head(_ scope: ConversationScope) async throws -> UnreadHead? {
    for _ in 0..<3 {
      try Task.checkCancellation()
      let group = try await source.unreadGroup(scope)
      if group.unread == 0 { return nil }
      let page = try await source.unreadPage(scope, before: nil, cursor: nil, limit: 1)
      let after = try await source.unreadGroup(scope)
      guard group.unread == after.unread else { continue }
      guard let last = page.messages.first else {
        throw AppFailure.message("Alpha 有未读但没有返回末条消息")
      }
      let resolvedName = after.name.isEmpty ? group.name : after.name
      return UnreadHead(count: group.unread, lastID: last.id, timestamp: last.timestamp, groupName: resolvedName)
    }
    throw UnreadBoundaryChangedError("未读边界持续变化，等待重新读取")
  }

  /// 批量读取多群未读边界（AlphaClient 下共享前后两次全量 `/sessions` 扫描，将 $2M+1$ 次请求降至 2 次）。
  public func heads(for scopes: [ConversationScope]) async throws -> [ConversationScope: Result<UnreadHead?, Error>] {
    try await source.heads(for: scopes)
  }

  public func load(_ scope: ConversationScope) async throws -> UnreadSnapshot {
    for _ in 0..<3 {
      try Task.checkCancellation()
      guard let initial = try await head(scope) else {
        return UnreadSnapshot(scope: scope, groupName: scope.group, messages: [])
      }
      var messages: [Message] = []
      messages.reserveCapacity(min(initial.count, 1024))
      var seen = Set<String>()
      var cursors = Set<String>()
      var cursor: String?
      // 毫秒上界固定在末条 + 1，同毫秒的先后顺序交给 Alpha 游标，不用时间戳代替消息 ID。
      let upper = initial.timestamp == Int64.max ? initial.timestamp : initial.timestamp + 1
      var boundaryChanged = false
      repeat {
        try Task.checkCancellation()
        let page = try await source.unreadPage(
          scope,
          before: upper,
          cursor: cursor,
          limit: min(200, initial.count - messages.count)
        )
        if messages.isEmpty, page.messages.first?.id != initial.lastID {
          boundaryChanged = true
          break
        }
        let previousCount = messages.count
        for message in page.messages {
          guard message.accountID == scope.account,
                message.groupID == scope.group,
                message.timestamp < upper else {
            throw AppFailure.message("Alpha 分页返回了范围外消息")
          }
          if seen.insert(message.id).inserted {
            messages.append(message)
          }
        }
        guard messages.count <= initial.count else {
          throw AppFailure.message("Alpha 分页超出请求范围")
        }
        if messages.count == initial.count { break }
        guard messages.count > previousCount,
              let next = page.cursor,
              cursors.insert(next).inserted else {
          throw AppFailure.message("未读分页不完整或游标未推进，保留任务重试")
        }
        cursor = next
      } while messages.count < initial.count
      if boundaryChanged { continue }

      // ending == initial 已在 head(scope) 内部完成了前后两次 unreadGroup 数量核对及末条核对，
      // 直接复用已校验的 groupName，消除原先第 5 次全量 /sessions 请求。
      guard let ending = try await head(scope), ending == initial else { continue }
      let resolvedName = !ending.groupName.isEmpty
        ? ending.groupName
        : (!initial.groupName.isEmpty ? initial.groupName : scope.group)
      // 直接反转服务端的降序序列，保留同一时间戳下的稳定先后顺序。
      return UnreadSnapshot(scope: scope, groupName: resolvedName, messages: messages.reversed())
    }
    throw UnreadBoundaryChangedError("读取期间未读范围发生变化，未提交部分摘要，稍后重试")
  }
}

extension AlphaClient: UnreadSource {
  public func unreadGroup(_ scope: ConversationScope) async throws -> ChatGroup {
    guard let group = try await groups(account: scope.account).first(where: { $0.id == scope.group }) else {
      throw AppFailure.message("Alpha 未返回该群会话，保留任务重试")
    }
    return group
  }

  public func unreadPage(_ scope: ConversationScope, before: Int64?, cursor: String?, limit: Int) async throws -> MessagePage {
    let page = try await messages(
      account: scope.account,
      group: scope.group,
      after: nil,
      before: before,
      cursor: cursor,
      limit: limit,
      order: "desc"
    )
    return MessagePage(messages: page.messages, cursor: page.cursor)
  }

  /// 按账号分组批量校验多群未读边界：每轮共享前态 1 次 + 后态 1 次全量 `/sessions` 扫描，严格等价于单群双重边界校验。
  public func heads(for scopes: [ConversationScope]) async throws -> [ConversationScope: Result<UnreadHead?, Error>] {
    guard !scopes.isEmpty else { return [:] }
    var results: [ConversationScope: Result<UnreadHead?, Error>] = [:]
    results.reserveCapacity(scopes.count)

    let groupedByAccount = Dictionary(grouping: scopes, by: \.account)
    for (account, accountScopes) in groupedByAccount {
      var pending = Array(Set(accountScopes)).sorted { $0.group < $1.group }
      for attempt in 0..<3 where !pending.isEmpty {
        try Task.checkCancellation()
        let beforeList = try await groups(account: account)
        let beforeByID = Dictionary(beforeList.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        var candidates: [ConversationScope: (beforeUnread: Int, beforeName: String, last: Message?)] = [:]
        var nextPending: [ConversationScope] = []

        for scope in pending {
          try Task.checkCancellation()
          guard let beforeGroup = beforeByID[scope.group] else {
            results[scope] = .failure(AppFailure.message("Alpha 未返回该群会话，保留任务重试"))
            continue
          }
          if beforeGroup.unread == 0 {
            candidates[scope] = (0, beforeGroup.name, nil)
            continue
          }
          do {
            let page = try await unreadPage(scope, before: nil, cursor: nil, limit: 1)
            guard let last = page.messages.first else {
              results[scope] = .failure(AppFailure.message("Alpha 有未读但没有返回末条消息"))
              continue
            }
            candidates[scope] = (beforeGroup.unread, beforeGroup.name, last)
          } catch is CancellationError {
            throw CancellationError()
          } catch {
            results[scope] = .failure(error)
          }
        }

        guard !candidates.isEmpty else {
          pending = []
          break
        }

        try Task.checkCancellation()
        let afterList = try await groups(account: account)
        let afterByID = Dictionary(afterList.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })

        for (scope, candidate) in candidates {
          guard let afterGroup = afterByID[scope.group] else {
            results[scope] = .failure(AppFailure.message("Alpha 未返回该群会话，保留任务重试"))
            continue
          }
          guard afterGroup.unread == candidate.beforeUnread else {
            if attempt == 2 {
              results[scope] = .failure(UnreadBoundaryChangedError("未读边界持续变化，等待重新读取"))
            } else {
              nextPending.append(scope)
            }
            continue
          }
          if candidate.beforeUnread == 0 {
            results[scope] = .success(nil)
          } else if let last = candidate.last {
            let resolvedName = afterGroup.name.isEmpty ? candidate.beforeName : afterGroup.name
            results[scope] = .success(
              UnreadHead(
                count: candidate.beforeUnread,
                lastID: last.id,
                timestamp: last.timestamp,
                groupName: resolvedName
              )
            )
          }
        }
        pending = nextPending
      }
    }
    return results
  }
}
