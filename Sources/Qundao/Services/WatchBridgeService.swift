import Darwin
import Foundation
import QundaoCore

/// 面向本地手表桥接（小黑监控）的轻量只读导出与已阅回写服务。
/// 约束：
/// - 仅导出「与我有关」且尚待阅的关注条目（复用 AppStore.pendingAttentionWithTags），绝不包含普通无关群摘要；
/// - 导出编码、fsync 与原子落盘全部在私有串行后台队列执行，绝不阻塞主线程 120Hz 刘海动画；
/// - 导出目录强制收紧为 0700，文件通过 POSIX open(O_CREAT|O_EXCL|O_NOFOLLOW) + fchmod(0600) + fsync + rename 原子替换，失败零 .tmp 泄漏；
/// - 接收分布式通知 `cn.kiliter.qundao.watch.markRead` 后，原子标记群岛已阅，不改动微信已读状态，绝不写入聊天原文到普通运行日志。
@MainActor
final class WatchBridgeService {
  static let markReadNotification = Notification.Name("cn.kiliter.qundao.watch.markRead")
  static let fileName = "watch_attention.json"

  struct ExportEvidence: Codable, Equatable, Sendable {
    let sender: String
    let ts: Int64
    let text: String
  }

  struct ExportItem: Codable, Equatable, Sendable {
    let id: String
    let kind: String
    let group: String
    let tag: String
    let urgent: Bool
    let ts: Int64
    let summary: String
    let reason: String
    let evidence: [ExportEvidence]
  }

  struct ExportPayload: Codable, Equatable, Sendable {
    let version: Int
    let accountID: String
    let exportedAt: Int64
    let count: Int
    let items: [ExportItem]

    init(
      version: Int,
      accountID: String,
      exportedAt: Int64 = Int64(Date().timeIntervalSince1970),
      count: Int,
      items: [ExportItem]
    ) {
      self.version = version
      self.accountID = accountID
      self.exportedAt = exportedAt
      self.count = count
      self.items = items
    }

    /// 内容去重比较忽略 `exportedAt`，仅在实质字段变化或强制刷新时才落盘。
    static func == (lhs: ExportPayload, rhs: ExportPayload) -> Bool {
      lhs.version == rhs.version
        && lhs.accountID == rhs.accountID
        && lhs.count == rhs.count
        && lhs.items == rhs.items
    }
  }

  /// 线程安全生命周期容器，支持在 nonisolated `deinit` 中安全移除 observer 与取消防抖任务。
  private final class LifecycleHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var observer: NSObjectProtocol?
    private var pendingExport: Task<Void, Never>?

    var hasObserver: Bool {
      lock.lock()
      defer { lock.unlock() }
      return observer != nil
    }

    var hasPendingExport: Bool {
      lock.lock()
      defer { lock.unlock() }
      return pendingExport != nil
    }

    func setObserver(_ next: NSObjectProtocol?) {
      lock.lock()
      let old = observer
      observer = next
      lock.unlock()
      if let old {
        DistributedNotificationCenter.default().removeObserver(old)
      }
    }

    func setPendingExport(_ task: Task<Void, Never>?) {
      lock.lock()
      let old = pendingExport
      pendingExport = task
      lock.unlock()
      old?.cancel()
    }

    func clearPendingExport() {
      lock.lock()
      pendingExport = nil
      lock.unlock()
    }

    @discardableResult
    func cancelPendingExport() -> Bool {
      lock.lock()
      let old = pendingExport
      pendingExport = nil
      lock.unlock()
      old?.cancel()
      return old != nil
    }

    func teardown() {
      lock.lock()
      let oldObserver = observer
      let oldTask = pendingExport
      observer = nil
      pendingExport = nil
      lock.unlock()
      oldTask?.cancel()
      if let oldObserver {
        DistributedNotificationCenter.default().removeObserver(oldObserver)
      }
    }

    deinit {
      teardown()
    }
  }

  /// 串行后台落盘器（latest-wins 合并写入 + 复用单个 JSONEncoder），与 `@MainActor` 彻底解耦。
  private final class ExportWriter: @unchecked Sendable {
    private let fileURL: URL
    private let log: EventLog
    private let queue = DispatchQueue(label: "qundao.watchbridge", qos: .utility)
    private let lock = NSLock()
    private var pending: (payload: ExportPayload, force: Bool)?
    private var scheduled = false

    // 以下状态仅在 `queue` 内访问。
    private let encoder: JSONEncoder = {
      let e = JSONEncoder()
      e.outputFormatting = [.sortedKeys]
      return e
    }()
    private var lastWrittenPayload: ExportPayload?

    init(fileURL: URL, log: EventLog) {
      self.fileURL = fileURL
      self.log = log
    }

    func enqueue(_ payload: ExportPayload, force: Bool) {
      let shouldSchedule: Bool
      lock.lock()
      if let existing = pending {
        pending = (payload, existing.force || force)
      } else {
        pending = (payload, force)
      }
      if !scheduled {
        scheduled = true
        shouldSchedule = true
      } else {
        shouldSchedule = false
      }
      lock.unlock()

      if shouldSchedule {
        queue.async { [self] in
          self.drain()
        }
      }
    }

    /// 同步等待串行后台队列排空；供 `stop()` 退出冲刷与单元测试调用。
    func flush() {
      queue.sync {
        self.drain()
      }
    }

    private func drain() {
      while true {
        lock.lock()
        guard let next = pending else {
          scheduled = false
          lock.unlock()
          return
        }
        pending = nil
        lock.unlock()

        writeIfNeeded(next.payload, force: next.force)
      }
    }

    private func writeIfNeeded(_ payload: ExportPayload, force: Bool) {
      if !force, payload == lastWrittenPayload, FileManager.default.fileExists(atPath: fileURL.path) {
        return
      }
      do {
        let data = try encoder.encode(payload)
        try Self.writeAtomically(data: data, to: fileURL)
        lastWrittenPayload = payload
      } catch {
        log.write("警告", "手表关注摘要导出失败", error.localizedDescription)
      }
    }

    private static func writeAtomically(data: Data, to url: URL) throws {
      let fm = FileManager.default
      let dir = url.deletingLastPathComponent()
      try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      // 备份恢复或既有目录权限偏宽时，必须显式收紧为 0700。
      try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)

      let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
      let tmpPath = tmp.path
      let (fd, openErr): (Int32, Int32) = tmpPath.withCString { cPath in
        let descriptor = Darwin.open(
          cPath,
          O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
          mode_t(0o600)
        )
        return (descriptor, descriptor < 0 ? errno : 0)
      }
      guard fd >= 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: openErr) ?? .EIO)
      }

      var fdOpen = true
      var renamed = false
      defer {
        if fdOpen {
          _ = Darwin.close(fd)
        }
        if !renamed {
          _ = tmpPath.withCString { Darwin.unlink($0) }
        }
      }

      if Darwin.fchmod(fd, mode_t(0o600)) != 0 {
        let err = errno
        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
      }

      try data.withUnsafeBytes { rawBuffer in
        guard let baseAddress = rawBuffer.baseAddress, rawBuffer.count > 0 else { return }
        var totalWritten = 0
        while totalWritten < rawBuffer.count {
          let ptr = baseAddress.advanced(by: totalWritten)
          let remaining = rawBuffer.count - totalWritten
          let written = Darwin.write(fd, ptr, remaining)
          if written < 0 {
            let err = errno
            if err == EINTR { continue }
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
          }
          if written == 0 {
            throw POSIXError(.EIO)
          }
          totalWritten += written
        }
      }

      while Darwin.fsync(fd) != 0 {
        let err = errno
        if err == EINTR { continue }
        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
      }

      fdOpen = false
      if Darwin.close(fd) != 0 {
        let err = errno
        throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
      }

      let (renameResult, renameErr): (Int32, Int32) = tmpPath.withCString { src in
        url.path.withCString { dst in
          let rc = Darwin.rename(src, dst)
          return (rc, rc != 0 ? errno : 0)
        }
      }
      if renameResult != 0 {
        throw POSIXError(POSIXErrorCode(rawValue: renameErr) ?? .EIO)
      }
      renamed = true
    }
  }

  private let store: AppStore
  private let fileURL: URL
  private let writer: ExportWriter
  private let lifecycle = LifecycleHolder()
  private var isRunning = false
  private var suppressFeedCallback = false

  init(store: AppStore, fileURL: URL? = nil) {
    self.store = store
    let targetURL = fileURL ?? store.disk.directory.appendingPathComponent(Self.fileName)
    self.fileURL = targetURL
    self.writer = ExportWriter(fileURL: targetURL, log: store.log)
  }

  deinit {
    lifecycle.teardown()
  }

  func start() {
    isRunning = true
    store.onAttentionFeedChanged = { [weak self] in
      self?.handleAttentionFeedChanged()
    }
    if !lifecycle.hasObserver {
      let token = DistributedNotificationCenter.default().addObserver(
        forName: Self.markReadNotification,
        object: nil,
        queue: .main
      ) { [weak self] notification in
        let entryID = (notification.object as? String)
          ?? (notification.userInfo?["entryID"] as? String)
        let accountID = notification.userInfo?["accountID"] as? String
        guard let entryID, !entryID.isEmpty else { return }
        MainActor.assumeIsolated {
          guard let self, self.isRunning else { return }
          self.handleMarkRead(entryID: entryID, accountID: accountID)
        }
      }
      lifecycle.setObserver(token)
    }
    exportNow(force: true)
  }

  func stop() {
    let wasRunning = isRunning
    let hadPending = lifecycle.cancelPendingExport()
    isRunning = false
    lifecycle.setObserver(nil)
    store.onAttentionFeedChanged = nil
    if wasRunning || hadPending {
      exportNow(force: false)
    }
    flush()
  }

  func flush() {
    writer.flush()
  }

  private func handleAttentionFeedChanged() {
    guard isRunning, !suppressFeedCallback else { return }
    scheduleExport()
  }

  func scheduleExport() {
    guard isRunning, !lifecycle.hasPendingExport else { return }
    let task = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 120_000_000)
      guard !Task.isCancelled, let self, self.isRunning else { return }
      self.lifecycle.clearPendingExport()
      self.exportNow(force: false)
    }
    lifecycle.setPendingExport(task)
  }

  func buildPayload(maxItems: Int = 12) -> ExportPayload {
    let nowSec = Int64(Date().timeIntervalSince1970)
    let account = store.preferences.accountID
    guard !account.isEmpty else {
      return ExportPayload(version: 1, accountID: "", exportedAt: nowSec, count: 0, items: [])
    }
    let limit = max(0, maxItems)
    let assembled = store.pendingAttentionWithTags
    // 严格只保留当前账号「与我有关」且尚待阅的条目（普通无关群摘要绝不下发手表）
    var totalCount = 0
    var items: [ExportItem] = []
    items.reserveCapacity(min(assembled.entries.count, limit))
    for entry in assembled.entries {
      switch entry {
      case .summary(let digest):
        guard digest.accountID == account, digest.related, digest.isAttentionPending else { continue }
        totalCount += 1
        guard items.count < limit else { continue }
        let mergedTags = (assembled.tags[entry.id] ?? []).filter {
          $0.message.accountID == account && $0.status == "pending"
        }
        let tag = Self.summaryTag(mergedTags: mergedTags)
        let sortedEvidence = Self.selectSummaryEvidence(digest.evidence, mergedTags: mergedTags, limit: 4)
        items.append(ExportItem(
          id: entry.id,
          kind: "summary",
          group: Self.cleanText(digest.groupName, maxChars: 36),
          tag: tag,
          urgent: !mergedTags.isEmpty,
          ts: Int64(entry.date.timeIntervalSince1970),
          summary: Self.cleanText(digest.text, maxChars: 220),
          reason: Self.cleanText(digest.relevanceReason, maxChars: 80),
          evidence: sortedEvidence
        ))
      case .response(let attention):
        guard attention.message.accountID == account, attention.status == "pending" else { continue }
        totalCount += 1
        guard items.count < limit else { continue }
        let tag = Self.responseTag(attention)
        let msg = attention.message
        let summaryText = attention.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          ? msg.text : attention.title
        let ev = ExportEvidence(
          sender: Self.cleanText(msg.sender, maxChars: 24),
          ts: msg.timestamp > 10_000_000_000 ? msg.timestamp / 1000 : msg.timestamp,
          text: Self.cleanText(msg.text, maxChars: 140)
        )
        items.append(ExportItem(
          id: entry.id,
          kind: "response",
          group: Self.cleanText(attention.groupName, maxChars: 36),
          tag: tag,
          urgent: true,
          ts: Int64(entry.date.timeIntervalSince1970),
          summary: Self.cleanText(summaryText, maxChars: 220),
          reason: Self.cleanText(attention.reason, maxChars: 80),
          evidence: [ev]
        ))
      }
    }
    return ExportPayload(
      version: 1,
      accountID: account,
      exportedAt: nowSec,
      count: totalCount,
      items: items
    )
  }

  func exportNow(force: Bool = false) {
    let payload = buildPayload()
    writer.enqueue(payload, force: force)
  }

  func handleMarkRead(entryID: String, accountID: String? = nil) {
    let isSummary = entryID.hasPrefix("summary|") && entryID.count > "summary|".count
    let isResponse = entryID.hasPrefix("response|") && entryID.count > "response|".count
    guard isSummary || isResponse else { return }

    let currentAccount = store.preferences.accountID
    guard !currentAccount.isEmpty else { return }
    if let accountID, !accountID.isEmpty, accountID != currentAccount {
      return
    }

    let entries = store.pendingAttentionWithTags.entries
    if let match = entries.first(where: { $0.id == entryID }) {
      suppressFeedCallback = true
      store.readFocusEntries([match])
      suppressFeedCallback = false

      let cleared: Bool
      switch match {
      case .summary(let digest):
        cleared = store.snapshot.digests.first(where: {
          $0.id == digest.id && $0.accountID == currentAccount
        })?.isAttentionPending != true
      case .response(let attention):
        cleared = store.snapshot.attentions.first(where: {
          $0.id == attention.id && $0.message.accountID == currentAccount
        })?.status != "pending"
      }

      guard cleared else {
        let reason = store.persistenceHealthy ? "本地状态持久化失败" : "本地状态不可写"
        store.log.write("警告", "手表已阅未生效", "条目 \(EventLog.ref(entryID))；\(reason)")
        return
      }

      _ = lifecycle.cancelPendingExport()
      exportNow(force: true)
      store.log.write("信息", "手表已阅", "条目 \(EventLog.ref(entryID))；已同步群岛状态")
      return
    }

    // 竞态兜底：独立提醒在手表点击已读前刚被新生成的相关摘要吸收为标签时，
    // 仅标记该提醒已阅，绝不误标覆盖它的新摘要（遵守不提前标记新增内容的规则）。
    if isResponse {
      let attentionID = String(entryID.dropFirst("response|".count))
      if store.snapshot.attentions.contains(where: {
        $0.id == attentionID && $0.message.accountID == currentAccount && $0.status == "pending"
      }) {
        suppressFeedCallback = true
        store.setViewed(attentionIDs: [attentionID])
        suppressFeedCallback = false

        let cleared = store.snapshot.attentions.first(where: {
          $0.id == attentionID && $0.message.accountID == currentAccount
        })?.status != "pending"

        guard cleared else {
          let reason = store.persistenceHealthy ? "本地状态持久化失败" : "本地状态不可写"
          store.log.write("警告", "手表已阅未生效", "条目 \(EventLog.ref(entryID))；\(reason)")
          return
        }

        _ = lifecycle.cancelPendingExport()
        exportNow(force: true)
        store.log.write("信息", "手表已阅", "条目 \(EventLog.ref(entryID))；已同步群岛状态")
        return
      }
    }

    // 可能已在群岛端标已阅、被覆盖或已切账号，仅走防抖同步以防高频冗余写盘。
    if isRunning {
      scheduleExport()
    }
  }

  private static func isDirectMention(_ attention: Attention) -> Bool {
    guard attention.definite else { return false }
    return attention.reason.contains("@")
      || attention.reason.contains("＠")
      || attention.reason.contains("提及")
  }

  private static func responseTag(_ attention: Attention) -> String {
    if isDirectMention(attention) { return "@你" }
    if attention.definite { return "直接找你" }
    return "需回应"
  }

  private static func summaryTag(mergedTags: [Attention]) -> String {
    if mergedTags.contains(where: isDirectMention) { return "@你" }
    if mergedTags.contains(where: \.definite) { return "直接找你" }
    if !mergedTags.isEmpty { return "需回应" }
    return "与你相关"
  }

  private static func selectSummaryEvidence(
    _ evidence: [Message],
    mergedTags: [Attention],
    limit: Int = 4
  ) -> [ExportEvidence] {
    guard limit > 0 else { return [] }
    let sortedAll = evidence.sorted {
      $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp < $1.timestamp
    }
    let chosen: [Message]
    if mergedTags.isEmpty {
      chosen = Array(sortedAll.suffix(limit))
    } else {
      let prioritizedTags = mergedTags.sorted { lhs, rhs in
        if lhs.definite != rhs.definite { return lhs.definite }
        if lhs.message.timestamp != rhs.message.timestamp {
          return lhs.message.timestamp > rhs.message.timestamp
        }
        return lhs.id < rhs.id
      }
      var selected: [Message] = []
      var selectedKeys: Set<String> = []
      selected.reserveCapacity(limit)
      for tag in prioritizedTags where selected.count < limit {
        let msg = tag.message
        if selectedKeys.insert(msg.key).inserted {
          selected.append(msg)
        }
      }
      if selected.count < limit {
        for msg in sortedAll.reversed() where selected.count < limit {
          if selectedKeys.insert(msg.key).inserted {
            selected.append(msg)
          }
        }
      }
      chosen = selected.sorted {
        $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp < $1.timestamp
      }
    }
    return chosen.map { msg in
      ExportEvidence(
        sender: cleanText(msg.sender, maxChars: 24),
        ts: msg.timestamp > 10_000_000_000 ? msg.timestamp / 1000 : msg.timestamp,
        text: cleanText(msg.text, maxChars: 140)
      )
    }
  }

  private static func cleanText(_ raw: String, maxChars: Int) -> String {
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
    if collapsed.count <= maxChars { return collapsed }
    let idx = collapsed.index(collapsed.startIndex, offsetBy: max(1, maxChars - 1))
    return String(collapsed[..<idx]) + "…"
  }
}
