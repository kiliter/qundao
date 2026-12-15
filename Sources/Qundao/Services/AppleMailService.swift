import AppKit
import Darwin
import Foundation
import QundaoCore

struct MailHeaderItem: Equatable, Sendable {
  var messageID: String
  var accountName: String
  var mailboxName: String
  var senderName: String
  var senderEmail: String
  var subject: String
  var receivedAt: Date

  init(
    messageID: String,
    accountName: String,
    mailboxName: String = "INBOX",
    senderName: String,
    senderEmail: String,
    subject: String,
    receivedAt: Date
  ) {
    self.messageID = messageID
    self.accountName = accountName
    self.mailboxName = mailboxName
    self.senderName = senderName
    self.senderEmail = senderEmail
    self.subject = subject
    self.receivedAt = receivedAt
  }
}

enum AppleMailProbeResult: Equatable, Sendable {
  case runningAndAuthorized(accounts: [String])
  case notRunning
  case permissionDenied(String)
  case probeFailed(String)
}

protocol MailSourceProtocol: Sendable {
  func isMailAppRunning() -> Bool
  func fetchAccountNames() async throws -> [String]
  func fetchRecentHeaders(since cutoffDate: Date, maxCount: Int, accountFilter: Set<String>) async throws -> [MailHeaderItem]
  func fetchMessageContent(messageID: String, accountName: String, mailboxName: String) async throws -> String
  func probe() async -> AppleMailProbeResult
  func launchMailApp() async -> Bool
}

extension MailSourceProtocol {
  func probe() async -> AppleMailProbeResult {
    guard isMailAppRunning() else { return .notRunning }
    do {
      let accounts = try await fetchAccountNames()
      return .runningAndAuthorized(accounts: accounts)
    } catch is CancellationError {
      return .probeFailed("探活已取消")
    } catch {
      return Self.classifyProbeError(error)
    }
  }

  func launchMailApp() async -> Bool {
    isMailAppRunning()
  }

  static func classifyProbeError(_ error: Error) -> AppleMailProbeResult {
    let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = message.lowercased()
    if message.contains("-1743")
      || lower.contains("not authorized")
      || message.contains("自动化权限")
      || message.contains("未授权")
    {
      return .permissionDenied(message)
    }
    if message.contains("-600")
      || lower.contains("isn't running")
      || lower.contains("isn’t running")
      || message.contains("未运行")
    {
      return .notRunning
    }
    return .probeFailed(message.isEmpty ? "探测 Apple Mail 状态失败" : message)
  }
}

/// 保证对单线程处理 AppleEvent 的 Mail.app 同一时刻最多只有 1 个 `osascript` 子进程在执行，支持取消排队。
private actor OSAScriptSerialGate {
  private struct Waiter {
    let id: UUID
    let continuation: CheckedContinuation<Void, Error>
  }

  private var isLocked = false
  private var waiters: [Waiter] = []

  func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
    try await acquire()
    defer { release() }
    return try await operation()
  }

  private func acquire() async throws {
    try Task.checkCancellation()
    if !isLocked {
      isLocked = true
      return
    }
    let waiterID = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
        if Task.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        if !isLocked {
          isLocked = true
          continuation.resume()
        } else {
          waiters.append(Waiter(id: waiterID, continuation: continuation))
        }
      }
    } onCancel: {
      Task { await self.cancelWaiter(id: waiterID) }
    }
  }

  private func cancelWaiter(id: UUID) {
    if let idx = waiters.firstIndex(where: { $0.id == id }) {
      let waiter = waiters.remove(at: idx)
      waiter.continuation.resume(throwing: CancellationError())
    }
  }

  private func release() {
    if waiters.isEmpty {
      isLocked = false
    } else {
      let next = waiters.removeFirst()
      next.continuation.resume()
    }
  }
}

/// 通过独立 `/usr/bin/osascript` 子进程与 Apple Mail 通信：
/// 1. 所有外部参数统一走 `on run argv` 传参，彻底杜绝邮件 ID / 账号名导致的 AppleScript 注入；
/// 2. 经 `OSAScriptSerialGate` 串行限流并在后台线程执行、带严格超时控制，既不阻塞群岛 UI，也不并发冲垮单线程 AppleEvent 的 Mail.app；
/// 3. 采用 `whose date received >= cutoffDate` 批量过滤与首尾方向自适应截取，消除乱序/升序收件箱早退漏信问题。
final class AppleMailScriptSource: MailSourceProtocol {
  static let recordSeparator = "\u{1E}"
  static let unitSeparator = "\u{1F}"

  let timeoutSeconds: TimeInterval
  private let serialGate = OSAScriptSerialGate()

  init(timeoutSeconds: TimeInterval = 25) {
    self.timeoutSeconds = max(3, timeoutSeconds)
  }

  func isMailAppRunning() -> Bool {
    !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.mail").isEmpty
  }

  func launchMailApp() async -> Bool {
    let resolvedURL: URL? = {
      if let bundleURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.mail") {
        return bundleURL
      }
      let systemMailURL = URL(fileURLWithPath: "/System/Applications/Mail.app")
      if FileManager.default.fileExists(atPath: systemMailURL.path) {
        return systemMailURL
      }
      return nil
    }()

    guard let appURL = resolvedURL else { return false }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    do {
      _ = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
      return true
    } catch {
      return false
    }
  }

  func fetchAccountNames() async throws -> [String] {
    let raw = try await runOSAScript(script: Self.accountNamesScript, arguments: [])
    return Self.parseAccountNamesOutput(raw)
  }

  func fetchRecentHeaders(
    since cutoffDate: Date,
    maxCount: Int,
    accountFilter: Set<String>
  ) async throws -> [MailHeaderItem] {
    let limit = max(1, maxCount)
    let capturedNow = Date()
    let maxAgeSeconds = max(1, Int(ceil(capturedNow.timeIntervalSince(cutoffDate))))
    let sortedFilter = accountFilter
      .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
      .filter { !$0.isEmpty }
      .sorted()

    var args = [String(maxAgeSeconds), String(limit)]
    args.append(contentsOf: sortedFilter)

    let raw = try await runOSAScript(script: Self.recentHeadersScript, arguments: args)
    return Self.parseRecentHeadersOutput(
      raw,
      capturedNow: capturedNow,
      cutoffDate: cutoffDate,
      limit: limit
    )
  }

  func fetchMessageContent(messageID: String, accountName: String, mailboxName: String) async throws -> String {
    let normalizedID = MailURLBuilder.normalizeMessageID(messageID)
    guard !normalizedID.isEmpty else { return "" }
    let raw = try await runOSAScript(
      script: Self.messageContentScript,
      arguments: [normalizedID, accountName, mailboxName, messageID]
    )
    return raw.trimmingCharacters(in: CharacterSet.newlines)
  }

  // MARK: - Internal Parsers (Testable)

  static func parseAccountNamesOutput(_ raw: String) -> [String] {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }
    var seen = Set<String>()
    var names: [String] = []
    for part in trimmed.components(separatedBy: recordSeparator) {
      let name = part.trimmingCharacters(in: .whitespacesAndNewlines)
      if !name.isEmpty, seen.insert(name).inserted {
        names.append(name)
      }
    }
    return names
  }

  static func parseRecentHeadersOutput(
    _ raw: String,
    capturedNow: Date,
    cutoffDate: Date,
    limit: Int
  ) -> [MailHeaderItem] {
    let clampedLimit = max(1, limit)
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return [] }

    var items: [MailHeaderItem] = []
    var seenKeys = Set<String>()

    for row in trimmed.components(separatedBy: recordSeparator) where !row.isEmpty {
      let fields = row.components(separatedBy: unitSeparator)
      guard fields.count >= 6 else { continue }

      let rawMessageID = cleanControlCharacters(fields[0])
      let normalizedID = MailURLBuilder.normalizeMessageID(rawMessageID)
      guard !normalizedID.isEmpty else { continue }

      let accountName = cleanControlCharacters(fields[1])
      let mailboxName = cleanControlCharacters(fields[2])
      let rawSender = cleanControlCharacters(fields[3])
      let subject = cleanControlCharacters(fields[4])
      let ageSec = Int(fields[5].trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
      let receivedAt = capturedNow.addingTimeInterval(-TimeInterval(ageSec))

      guard receivedAt >= cutoffDate.addingTimeInterval(-1) else { continue }

      let resolvedAccount = accountName.isEmpty ? "默认邮箱" : accountName
      let dedupKey = "\(resolvedAccount)|\(normalizedID)"
      guard seenKeys.insert(dedupKey).inserted else { continue }

      let parsedSender = parseSender(rawSender)
      items.append(
        MailHeaderItem(
          messageID: normalizedID,
          accountName: resolvedAccount,
          mailboxName: mailboxName.isEmpty ? "INBOX" : mailboxName,
          senderName: parsedSender.name,
          senderEmail: parsedSender.email,
          subject: subject.isEmpty ? "（无主题）" : subject,
          receivedAt: receivedAt
        )
      )
    }

    items.sort { lhs, rhs in
      if lhs.receivedAt != rhs.receivedAt {
        return lhs.receivedAt > rhs.receivedAt
      }
      return lhs.messageID < rhs.messageID
    }
    if items.count > clampedLimit {
      return Array(items.prefix(clampedLimit))
    }
    return items
  }

  /// 解析 `"周敏 (财务BP) <zhoumin@corp.example.com>"` 为姓名与邮箱地址。
  static func parseSender(_ raw: String) -> (name: String, email: String) {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return ("未知发件人", "") }

    if let openIdx = trimmed.lastIndex(of: "<"),
       let closeIdx = trimmed.lastIndex(of: ">"),
       openIdx < closeIdx {
      let email = String(trimmed[trimmed.index(after: openIdx)..<closeIdx])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      var displayName = String(trimmed[..<openIdx])
        .trimmingCharacters(in: .whitespacesAndNewlines)
      displayName = stripSurroundingQuotes(displayName)
      if displayName.isEmpty {
        displayName = fallbackDisplayName(fromEmail: email)
      }
      return (displayName, email)
    }

    let unquoted = stripSurroundingQuotes(trimmed)
    if unquoted.contains("@") && !unquoted.contains(" ") {
      return (fallbackDisplayName(fromEmail: unquoted), unquoted)
    }
    return (unquoted.isEmpty ? "未知发件人" : unquoted, "")
  }

  private static func stripSurroundingQuotes(_ text: String) -> String {
    var result = text
    while (result.hasPrefix("\"") && result.hasSuffix("\""))
      || (result.hasPrefix("'") && result.hasSuffix("'")),
      result.count >= 2 {
      result.removeFirst()
      result.removeLast()
      result = result.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return result
  }

  private static func fallbackDisplayName(fromEmail email: String) -> String {
    guard !email.isEmpty else { return "未知发件人" }
    if let at = email.firstIndex(of: "@"), at > email.startIndex {
      return String(email[..<at])
    }
    return email
  }

  private static func cleanControlCharacters(_ text: String) -> String {
    text
      .replacingOccurrences(of: recordSeparator, with: " ")
      .replacingOccurrences(of: unitSeparator, with: " ")
      .replacingOccurrences(of: "\r", with: " ")
      .replacingOccurrences(of: "\n", with: " ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  // MARK: - Off-Main-Thread Serialized osascript Runner

  private final class ProcessExecutionState: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var killWorkItem: DispatchWorkItem?
    private var finished = false
    private(set) var timedOut = false
    private(set) var cancelled = false

    func attach(_ proc: Process) -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if cancelled {
        return false
      }
      process = proc
      return true
    }

    func markTimedOutAndTerminate() {
      let proc: Process? = {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }
        timedOut = true
        return process
      }()
      scheduleTerminate(proc)
    }

    func markCancelledAndTerminate() {
      let proc: Process? = {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return nil }
        cancelled = true
        return process
      }()
      scheduleTerminate(proc)
    }

    /// 精确返回当次是否赢得完成权，并在完成时立即取消挂起的 SIGKILL 定时器以释放 Process 引用。
    func tryClaimCompletion() -> Bool {
      lock.lock()
      guard !finished else {
        lock.unlock()
        return false
      }
      finished = true
      let item = killWorkItem
      killWorkItem = nil
      process = nil
      lock.unlock()
      item?.cancel()
      return true
    }

    private func scheduleTerminate(_ proc: Process?) {
      guard let proc, proc.isRunning else { return }
      proc.terminate()
      let pid = proc.processIdentifier
      guard pid > 0 else { return }
      let work = DispatchWorkItem {
        if proc.isRunning {
          _ = kill(pid, SIGKILL)
        }
      }
      lock.lock()
      if !finished {
        killWorkItem?.cancel()
        killWorkItem = work
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.0, execute: work)
      } else {
        lock.unlock()
      }
    }
  }

  private final class PipeOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var stdout = Data()
    private var stderr = Data()

    func setStdout(_ data: Data) {
      lock.withLock { stdout = data }
    }

    func setStderr(_ data: Data) {
      lock.withLock { stderr = data }
    }

    func snapshot() -> (stdout: Data, stderr: Data) {
      lock.withLock { (stdout, stderr) }
    }
  }

  private func runOSAScript(script: String, arguments: [String]) async throws -> String {
    let timeout = self.timeoutSeconds
    return try await serialGate.withPermit {
      try await Self.executeOSAScriptProcess(script: script, arguments: arguments, timeout: timeout)
    }
  }

  private static func executeOSAScriptProcess(
    script: String,
    arguments: [String],
    timeout: TimeInterval
  ) async throws -> String {
    let state = ProcessExecutionState()
    let outputBuffer = PipeOutputBuffer()

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          let process = Process()
          process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
          process.arguments = ["-e", script] + arguments

          let stdoutPipe = Pipe()
          let stderrPipe = Pipe()
          process.standardOutput = stdoutPipe
          process.standardError = stderrPipe

          guard state.attach(process) else {
            if state.tryClaimCompletion() {
              continuation.resume(throwing: CancellationError())
            }
            return
          }

          let ioGroup = DispatchGroup()
          // Enter the group for BOTH pipes BEFORE process.run() so a fast-exiting osascript
          // (e.g. -1743 / -600) can never trigger ioGroup.notify before pipe drains finish.
          ioGroup.enter()
          ioGroup.enter()

          let timeoutItem = DispatchWorkItem {
            state.markTimedOutAndTerminate()
          }
          DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutItem)

          process.terminationHandler = { terminated in
            timeoutItem.cancel()
            ioGroup.notify(queue: DispatchQueue.global(qos: .userInitiated)) {
              guard state.tryClaimCompletion() else { return }
              if state.cancelled {
                continuation.resume(throwing: CancellationError())
                return
              }
              if state.timedOut {
                continuation.resume(
                  throwing: AppFailure.message("读取 Apple Mail 超时（超过 \(Int(timeout)) 秒），请检查邮件应用是否无响应")
                )
                return
              }
              let (stdoutData, stderrData) = outputBuffer.snapshot()
              let status = terminated.terminationStatus
              if status == 0 {
                continuation.resume(returning: String(decoding: stdoutData, as: UTF8.self))
              } else {
                let errText = String(decoding: stderrData, as: UTF8.self)
                  .trimmingCharacters(in: .whitespacesAndNewlines)
                continuation.resume(throwing: translateOSAScriptError(errText, status: status))
              }
            }
          }

          do {
            try process.run()
          } catch {
            timeoutItem.cancel()
            ioGroup.leave()
            ioGroup.leave()
            if state.tryClaimCompletion() {
              continuation.resume(throwing: AppFailure.message("无法启动 AppleScript 执行器：\(error.localizedDescription)"))
            }
            return
          }

          DispatchQueue.global(qos: .userInitiated).async {
            defer { ioGroup.leave() }
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            outputBuffer.setStdout(data)
          }

          DispatchQueue.global(qos: .userInitiated).async {
            defer { ioGroup.leave() }
            let data = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            outputBuffer.setStderr(data)
          }
        }
      }
    } onCancel: {
      state.markCancelledAndTerminate()
    }
  }

  static func translateOSAScriptError(_ stderr: String, status: Int32) -> Error {
    let lower = stderr.lowercased()
    if stderr.contains("-1743") || lower.contains("not authorized") {
      return AppFailure.message("未获得控制 Apple Mail 的自动化权限，请在「系统设置 → 隐私与安全性 → 自动化」中允许群岛访问邮件")
    }
    if stderr.contains("-600") || lower.contains("isn’t running") || lower.contains("isn't running") {
      return AppFailure.message("Apple Mail 当前未运行")
    }
    if stderr.isEmpty {
      return AppFailure.message("Apple Mail 脚本执行失败（退出码 \(status)）")
    }
    return AppFailure.message("读取 Apple Mail 失败：\(stderr)")
  }

  // MARK: - Parameterized AppleScript Templates (on run argv)

  static let accountNamesScript = #"""
  on run argv
    set rs to ASCII character 30
    set outList to {}
    tell application "Mail"
      repeat with acc in every account
        try
          set accName to (name of acc) as text
          if accName is not "" then
            set end of outList to accName
          end if
        end try
      end repeat
    end tell
    set AppleScript's text item delimiters to rs
    set joined to outList as text
    set AppleScript's text item delimiters to ""
    return joined
  end run
  """#

  static let recentHeadersScript = #"""
  on run argv
    set maxAgeSec to (item 1 of argv) as integer
    set perAccLimit to (item 2 of argv) as integer
    set hasFilter to ((count of argv) > 2)
    set filterList to {}
    if hasFilter then
      set filterList to items 3 thru -1 of argv
    end if
    set us to ASCII character 31
    set rs to ASCII character 30
    set nowDate to (current date)
    set cutoffDate to nowDate - maxAgeSec
    set rows to {}
    tell application "Mail"
      repeat with acc in every account
        try
          set accName to (name of acc) as text
          if (not hasFilter) or (filterList contains accName) then
            set inboxBox to missing value
            set boxName to ""
            if exists mailbox "INBOX" of acc then
              set inboxBox to mailbox "INBOX" of acc
              set boxName to "INBOX"
            else if exists mailbox "Inbox" of acc then
              set inboxBox to mailbox "Inbox" of acc
              set boxName to "Inbox"
            else if exists mailbox "收件箱" of acc then
              set inboxBox to mailbox "收件箱" of acc
              set boxName to "收件箱"
            else
              repeat with mb in every mailbox of acc
                set mbName to (name of mb) as text
                if mbName is "INBOX" or mbName is "Inbox" or mbName is "inbox" or mbName is "收件箱" then
                  set inboxBox to mb
                  set boxName to mbName
                  exit repeat
                end if
              end repeat
            end if
            if inboxBox is not missing value then
              set matchedMsgs to {}
              try
                set matchedMsgs to (every message of inboxBox whose date received >= cutoffDate)
              on error
                set totalCount to count of messages of inboxBox
                if totalCount > 0 then
                  set scanCap to perAccLimit * 4
                  if scanCap < 200 then set scanCap to 200
                  if scanCap > totalCount then set scanCap to totalCount
                  set firstDate to date received of message 1 of inboxBox
                  set lastDate to date received of message totalCount of inboxBox
                  if lastDate > firstDate then
                    repeat with idx from totalCount to (totalCount - scanCap + 1) by -1
                      try
                        set candidate to message idx of inboxBox
                        if (date received of candidate) >= cutoffDate then
                          set end of matchedMsgs to candidate
                        end if
                      end try
                    end repeat
                  else
                    repeat with idx from 1 to scanCap
                      try
                        set candidate to message idx of inboxBox
                        if (date received of candidate) >= cutoffDate then
                          set end of matchedMsgs to candidate
                        end if
                      end try
                    end repeat
                  end if
                end if
              end try
              set mCount to count of matchedMsgs
              if mCount > 0 then
                set reverseIter to false
                if mCount > 1 then
                  try
                    if (date received of (item mCount of matchedMsgs)) > (date received of (item 1 of matchedMsgs)) then
                      set reverseIter to true
                    end if
                  end try
                end if
                set collected to 0
                if reverseIter then
                  repeat with mIdx from mCount to 1 by -1
                    if collected >= perAccLimit then exit repeat
                    try
                      set msg to item mIdx of matchedMsgs
                      set msgID to (message id of msg) as text
                      if msgID is not "" then
                        set msgDate to date received of msg
                        set ageSec to ((nowDate - msgDate) as integer)
                        if ageSec <= maxAgeSec then
                          set subj to ""
                          try
                            set subj to (subject of msg) as text
                          end try
                          set sndr to ""
                          try
                            set sndr to (sender of msg) as text
                          end try
                          set end of rows to (msgID & us & accName & us & boxName & us & sndr & us & subj & us & (ageSec as text))
                          set collected to collected + 1
                        end if
                      end if
                    end try
                  end repeat
                else
                  repeat with mIdx from 1 to mCount
                    if collected >= perAccLimit then exit repeat
                    try
                      set msg to item mIdx of matchedMsgs
                      set msgID to (message id of msg) as text
                      if msgID is not "" then
                        set msgDate to date received of msg
                        set ageSec to ((nowDate - msgDate) as integer)
                        if ageSec <= maxAgeSec then
                          set subj to ""
                          try
                            set subj to (subject of msg) as text
                          end try
                          set sndr to ""
                          try
                            set sndr to (sender of msg) as text
                          end try
                          set end of rows to (msgID & us & accName & us & boxName & us & sndr & us & subj & us & (ageSec as text))
                          set collected to collected + 1
                        end if
                      end if
                    end try
                  end repeat
                end if
              end if
            end if
          end if
        end try
      end repeat
    end tell
    set AppleScript's text item delimiters to rs
    set outputText to rows as text
    set AppleScript's text item delimiters to ""
    return outputText
  end run
  """#

  static let messageContentScript = #"""
  on run argv
    set normID to item 1 of argv
    set targetAcc to item 2 of argv
    set targetBox to item 3 of argv
    set rawID to item 4 of argv
    set bracketID to "<" & normID & ">"
    tell application "Mail"
      if targetAcc is not "" and targetBox is not "" then
        try
          set mb to mailbox targetBox of account targetAcc
          set m1 to (every message of mb whose message id is normID)
          if (count of m1) > 0 then return (content of (item 1 of m1)) as text
          if rawID is not normID then
            set m2 to (every message of mb whose message id is rawID)
            if (count of m2) > 0 then return (content of (item 1 of m2)) as text
          end if
          if bracketID is not rawID then
            set m3 to (every message of mb whose message id is bracketID)
            if (count of m3) > 0 then return (content of (item 1 of m3)) as text
          end if
        end try
      end if
      try
        set g1 to (every message of inbox whose message id is normID)
        if (count of g1) > 0 then return (content of (item 1 of g1)) as text
        if rawID is not normID then
          set g2 to (every message of inbox whose message id is rawID)
          if (count of g2) > 0 then return (content of (item 1 of g2)) as text
        end if
        if bracketID is not rawID then
          set g3 to (every message of inbox whose message id is bracketID)
          if (count of g3) > 0 then return (content of (item 1 of g3)) as text
        end if
      end try
    end tell
    return ""
  end run
  """#
}
