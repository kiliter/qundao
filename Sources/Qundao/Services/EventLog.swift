import CryptoKit
import Foundation
import QundaoCore

final class EventLog: @unchecked Sendable {
  static let shared = EventLog()
  let directory: URL
  let diagnostics: DiagnosticLogStore

  init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    .appendingPathComponent("Qundao/Logs", isDirectory: true)) {
    self.directory = directory
    diagnostics = DiagnosticLogStore(directory: directory.appendingPathComponent("Diagnostics", isDirectory: true))
  }

  /// 日志写入（含 fsync）放到串行队列，保持顺序且不阻塞主线程界面与动画。
  private let queue = DispatchQueue(label: "qundao.eventlog", qos: .utility)

  /// 仅在串行 `queue` 内访问的格式化器与目录状态。
  private let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
  private let dayFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"
    f.locale = Locale(identifier: "en_US_POSIX")
    return f
  }()
  private var directoryPrepared = false

  /// 退出或临时目录清理前等待已排队日志落盘；只从日志队列之外调用。
  func flush() { queue.sync {} }

  func record(_ item: DiagnosticRecord) {
    queue.async { [diagnostics] in
      do { try diagnostics.append(item) }
      catch { NSLog("群岛诊断日志写入失败：%@", error.localizedDescription) }
    }
  }

  func localDecision(_ message: Message, preferences: Preferences, selfID: String,
                     match: RuleMatch, semantic: Bool, action: String, elapsed: TimeInterval) {
    let reason: String
    switch match {
    case .definite(let value), .candidate(let value): reason = value
    case .none: reason = semantic ? "本地语义命中" : "未命中本地规则"
    }
    let input: [String: Any] = ["消息": ["账号": message.accountID, "群": message.groupID, "消息ID": message.id,
      "发送人ID": message.senderID, "发送人": message.sender, "正文": message.text, "提及": message.mentions],
      "当前用户": selfID, "称呼": preferences.names, "关键词": preferences.keywords,
      "启用语义": preferences.semanticEnabled, "判断方式": preferences.usesJev ? "Jev" : "本地"]
    let output: [String: Any] = ["本地相关": match != .none || semantic, "语义命中": semantic,
      "依据": reason, "后续动作": action]
    record(DiagnosticRecord(category: .local, event: action, scope: message.groupID,
      input: DiagnosticRecord.safeText(try? JSONSerialization.data(withJSONObject: input)),
      output: DiagnosticRecord.safeText(try? JSONSerialization.data(withJSONObject: output)),
      durationMS: Int(elapsed * 1000)))
  }

  func write(_ level: String = "信息", _ event: String, _ detail: String = "") {
    let date = Date()
    var diagnostic = DiagnosticRecord(
      category: .runtime,
      event: event,
      output: detail,
      error: level == "错误" ? detail : ""
    )
    diagnostic.date = date
    let diagnosticsStore = diagnostics
    queue.async { [self] in
      do { try diagnosticsStore.append(diagnostic) }
      catch { NSLog("群岛诊断日志写入失败：%@", error.localizedDescription) }
      appendEvent(level, event, detail, date: date)
    }
  }

  private func appendEvent(_ level: String, _ event: String, _ detail: String, date: Date) {
    do {
      let fm = FileManager.default
      if !directoryPrepared || !fm.fileExists(atPath: directory.path) {
        try fm.createDirectory(
          at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        directoryPrepared = true
      }
      let stamp = isoFormatter.string(from: date)
      let dayString = dayFormatter.string(from: date)
      let url = directory.appendingPathComponent("群岛-\(dayString).jsonl")
      let data = try JSONSerialization.data(
        withJSONObject: ["时间": stamp, "级别": level, "事件": event, "详情": detail],
        options: [.sortedKeys])
      if !fm.fileExists(atPath: url.path) {
        fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
      }
      let handle = try FileHandle(forWritingTo: url)
      defer { try? handle.close() }
      try handle.seekToEnd()
      var line = data
      line.append(10)
      try handle.write(contentsOf: line)
      try handle.synchronize()
      // 单文件 10 MB 滚动归档，历史不自动删除。
      if (try handle.offset()) > 10 * 1024 * 1024 {
        try handle.close()
        try fm.moveItem(
          at: url,
          to: directory.appendingPathComponent(
            "群岛-\(dayString)-\(Int(date.timeIntervalSince1970)).jsonl"))
      }
    } catch {
      directoryPrepared = false
      NSLog("群岛日志写入失败：%@", error.localizedDescription)
    }
  }

  static func ref(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
  }
}
