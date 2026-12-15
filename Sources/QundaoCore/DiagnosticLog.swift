import Foundation

public enum DiagnosticCategory: String, Codable, CaseIterable, Sendable {
  case local = "本地决策"
  case jev = "Jev 决策"
  case cpa = "CPA 摘要"
  case runtime = "运行事件"
}

public struct DiagnosticRecord: Codable, Identifiable, Equatable, Sendable {
  private static let bearerRegex: NSRegularExpression = {
    try! NSRegularExpression(pattern: "(?i)Bearer\\s+[A-Za-z0-9._~+/=-]+")
  }()

  private static let sensitiveKeyNames: Set<String> = [
    "authorization", "apikey", "token", "accesstoken", "refreshtoken", "password", "secret",
  ]

  public var id = UUID()
  public var date = Date()
  public var category: DiagnosticCategory
  public var event: String
  public var correlationID: String
  public var scope: String
  public var input: String
  public var output: String
  public var error: String
  public var durationMS: Int?
  public var statusCode: Int?

  public init(
    category: DiagnosticCategory,
    event: String,
    correlationID: String = UUID().uuidString,
    scope: String = "",
    input: String = "",
    output: String = "",
    error: String = "",
    durationMS: Int? = nil,
    statusCode: Int? = nil
  ) {
    self.category = category
    self.event = event
    self.correlationID = correlationID
    self.scope = scope
    self.input = input
    self.output = output
    self.error = error
    self.durationMS = durationMS
    self.statusCode = statusCode
  }

  /// 快速判断字符串是否可能是内嵌 JSON 对象或数组，避免对普通聊天文本执行无效的 JSONSerialization 解析。
  private static func looksLikeEmbeddedJSON(_ text: String) -> Bool {
    guard let firstNonSpace = text.unicodeScalars.first(where: {
      $0 != " " && $0 != "\t" && $0 != "\n" && $0 != "\r"
    }) else {
      return false
    }
    return firstNonSpace == "{" || firstNonSpace == "["
  }

  /// 仅接收请求体，禁止传入鉴权头；递归脱敏服务返回的密钥字段及已知密钥值。
  public static func safeText(_ data: Data?, secrets: [String] = []) -> String {
    guard let data, !data.isEmpty else { return "" }
    let orderedSecrets = secrets.filter { !$0.isEmpty }.sorted { $0.count > $1.count }

    func redact(_ text: String) -> String {
      var result = text
      for secret in orderedSecrets where result.contains(secret) {
        result = result.replacingOccurrences(of: secret, with: "[已隐藏]")
      }
      if result.range(of: "bearer", options: .caseInsensitive) != nil {
        let range = NSRange(result.startIndex..<result.endIndex, in: result)
        result = Self.bearerRegex.stringByReplacingMatches(
          in: result,
          range: range,
          withTemplate: "Bearer [已隐藏]"
        )
      }
      return result
    }

    func scrub(_ value: Any, depth: Int = 0) -> Any {
      if let object = value as? [String: Any] {
        var result: [String: Any] = [:]
        result.reserveCapacity(object.count)
        for (key, child) in object {
          let normalized = key.lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
          result[redact(key)] = Self.sensitiveKeyNames.contains(normalized)
            ? "[已隐藏]"
            : scrub(child, depth: depth + 1)
        }
        return result
      }
      if let array = value as? [Any] {
        return array.map { scrub($0, depth: depth + 1) }
      }
      if let string = value as? String {
        // Responses 的 content/output_text 常为内嵌 JSON 字符串；保持字符串协议形态，先解码脱敏再转义。
        if depth < 12,
           Self.looksLikeEmbeddedJSON(string),
           let nested = try? JSONSerialization.jsonObject(with: Data(string.utf8)),
           nested is [String: Any] || nested is [Any],
           let cleaned = try? JSONSerialization.data(
             withJSONObject: scrub(nested, depth: depth + 1),
             options: [.sortedKeys, .withoutEscapingSlashes]
           ) {
          return String(decoding: cleaned, as: UTF8.self)
        }
        return redact(string)
      }
      return value
    }

    if let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed),
       let clean = try? JSONSerialization.data(
         withJSONObject: scrub(json),
         options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes]
       ),
       let string = String(data: clean, encoding: .utf8) {
      return string
    }
    return redact(String(decoding: data, as: UTF8.self))
  }

  /// 仅在阅读时展开 Responses 的 input/content、output_text 等内嵌 JSON；归档仍保留协议结构。
  public static func readableText(_ text: String) -> String {
    guard Self.looksLikeEmbeddedJSON(text) else { return text }
    func expand(_ value: Any, depth: Int) -> Any {
      guard depth < 12 else { return value }
      if let object = value as? [String: Any] {
        return object.mapValues { expand($0, depth: depth + 1) }
      }
      if let array = value as? [Any] {
        return array.map { expand($0, depth: depth + 1) }
      }
      if let string = value as? String,
         Self.looksLikeEmbeddedJSON(string),
         let json = try? JSONSerialization.jsonObject(with: Data(string.utf8)),
         json is [String: Any] || json is [Any] {
        return expand(json, depth: depth + 1)
      }
      return value
    }
    guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)),
          let data = try? JSONSerialization.data(
            withJSONObject: expand(json, depth: 0),
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
          ) else {
      return text
    }
    return String(decoding: data, as: UTF8.self)
  }

  public static func model(
    category: DiagnosticCategory,
    event: String,
    id: String,
    endpoint: URL,
    request: Data?,
    response: Data? = nil,
    status: Int? = nil,
    started: Date,
    error: String = "",
    key: String
  ) -> DiagnosticRecord {
    DiagnosticRecord(
      category: category,
      event: event,
      correlationID: id,
      scope: endpoint.absoluteString,
      input: safeText(request, secrets: [key]),
      output: safeText(response, secrets: [key]),
      error: safeText(error.data(using: .utf8), secrets: [key]),
      durationMS: Int(Date().timeIntervalSince(started) * 1000),
      statusCode: status
    )
  }
}

public struct DiagnosticCursor: Equatable, Sendable {
  public var filename: String
  public var offset: UInt64

  public init(filename: String, offset: UInt64) {
    self.filename = filename
    self.offset = offset
  }
}

public struct DiagnosticPage: Equatable, Sendable {
  public var records: [DiagnosticRecord]
  public var next: DiagnosticCursor?

  public init(records: [DiagnosticRecord], next: DiagnosticCursor? = nil) {
    self.records = records
    self.next = next
  }
}

/// 按日、大小滚动归档。分页从文件末尾倒读，游标不受新日志追加影响。
public final class DiagnosticLogStore: @unchecked Sendable {
  private static let encoder = JSONEncoder()
  private static let decoder = JSONDecoder()

  private struct ActiveWriter {
    let prefix: String
    let url: URL
    let handle: FileHandle
    /// 上次由本实例以 `\n` 干净收尾后的文件总长度；若与实际长度不符（如外部写入残缺行），自动回查末尾换行。
    var knownCleanOffset: UInt64
  }

  public let directory: URL
  private let lock = NSLock()
  private let maxFileBytes: UInt64
  private var writes: UInt64 = 0
  private var directoryCreated = false
  private var activeWriter: ActiveWriter?
  private var subscribers: [UUID: AsyncStream<UInt64>.Continuation] = [:]

  public var revision: UInt64 {
    lock.lock()
    defer { lock.unlock() }
    return writes
  }

  public init(directory: URL, maxFileBytes: UInt64 = 10 * 1024 * 1024) {
    self.directory = directory
    self.maxFileBytes = maxFileBytes
  }

  deinit {
    try? activeWriter?.handle.close()
  }

  /// 订阅后先提供当前版本；高频写入合并为最新版本，不在内存重复保存正文。
  public func updates() -> AsyncStream<UInt64> {
    AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
      let id = UUID()
      continuation.onTermination = { [weak self] _ in
        guard let self else { return }
        self.lock.lock()
        self.subscribers.removeValue(forKey: id)
        self.lock.unlock()
      }
      lock.lock()
      subscribers[id] = continuation
      continuation.yield(writes)
      lock.unlock()
    }
  }

  public func append(_ record: DiagnosticRecord) throws {
    let encodedLine = try Self.encoder.encode(record)
    let prefix = "诊断-\(QundaoFormatters.formatLogDay(record.date))-"

    lock.lock()
    defer { lock.unlock() }

    if !directoryCreated || !FileManager.default.fileExists(atPath: directory.path) {
      try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      directoryCreated = true
    }

    var writer = try resolveWriter(forPrefix: prefix)
    var size = try writer.handle.seekToEnd()
    if size >= maxFileBytes {
      try? writer.handle.close()
      activeWriter = nil
      writer = try openNewRotatedWriter(forPrefix: prefix)
      size = 0
    }

    if size > 0 && size != writer.knownCleanOffset {
      try writer.handle.seek(toOffset: size - 1)
      let last = try writer.handle.read(upToCount: 1)
      size = try writer.handle.seekToEnd()
      if last?.last != 10 {
        try writer.handle.write(contentsOf: Data([10]))
        size += 1
      }
    }

    var payload = Data()
    payload.reserveCapacity(encodedLine.count + 1)
    payload.append(encodedLine)
    payload.append(10)
    try writer.handle.write(contentsOf: payload)
    try writer.handle.synchronize()
    writer.knownCleanOffset = size + UInt64(payload.count)
    activeWriter = writer

    writes &+= 1
    // 仅在成功落盘后通知。yield 不等待读取，且保持多线程写入版本的发布顺序。
    for subscriber in subscribers.values {
      subscriber.yield(writes)
    }
  }

  private func resolveWriter(forPrefix prefix: String) throws -> ActiveWriter {
    if let existing = activeWriter,
       existing.prefix == prefix,
       FileManager.default.fileExists(atPath: existing.url.path) {
      return existing
    }
    try? activeWriter?.handle.close()
    activeWriter = nil

    let files = try logFiles().filter { $0.lastPathComponent.hasPrefix(prefix) }
    if let current = files.first,
       let size = try current.resourceValues(forKeys: [.fileSizeKey]).fileSize,
       UInt64(max(0, size)) < maxFileBytes {
      let handle = try FileHandle(forUpdating: current)
      // 首次接管已有文件时令 knownCleanOffset 为 UInt64.max，强制首条写入核对末尾换行符
      let writer = ActiveWriter(prefix: prefix, url: current, handle: handle, knownCleanOffset: .max)
      activeWriter = writer
      return writer
    }
    return try openNewRotatedWriter(forPrefix: prefix, existingMatchingFiles: files)
  }

  private func openNewRotatedWriter(forPrefix prefix: String, existingMatchingFiles: [URL]? = nil) throws -> ActiveWriter {
    let files = try existingMatchingFiles ?? logFiles().filter { $0.lastPathComponent.hasPrefix(prefix) }
    // 保留旧文件路径不变，正在查看旧页的游标不会因滚动归档失效。
    let number = (files.compactMap { Int($0.deletingPathExtension().lastPathComponent.suffix(6)) }.max() ?? 0) + 1
    let fileURL = directory.appendingPathComponent(prefix + String(format: "%06d.jsonl", number))
    FileManager.default.createFile(atPath: fileURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
    let handle = try FileHandle(forUpdating: fileURL)
    let writer = ActiveWriter(prefix: prefix, url: fileURL, handle: handle, knownCleanOffset: 0)
    activeWriter = writer
    return writer
  }

  public func page(
    before cursor: DiagnosticCursor? = nil,
    category: DiagnosticCategory? = nil,
    limit: Int = 50
  ) throws -> DiagnosticPage {
    // 文件不会重命名；读取时固定长度，不持有写锁，历史扫描不阻塞实时消息入库。
    let files = try logFiles()
    let maxRecords = max(1, limit)
    var result: [DiagnosticRecord] = []
    result.reserveCapacity(min(maxRecords, 64))
    var next: DiagnosticCursor?
    for file in files {
      if let cursor, file.lastPathComponent > cursor.filename { continue }
      let handle = try FileHandle(forReadingFrom: file)
      defer { try? handle.close() }
      let size = try handle.seekToEnd()
      var end = (cursor?.filename == file.lastPathComponent) ? min(cursor!.offset, size) : size
      var carry = Data()
      while end > 0 {
        let start = end > 65536 ? end - 65536 : 0
        try handle.seek(toOffset: start)
        let chunk = try handle.read(upToCount: Int(end - start)) ?? Data()
        var data = chunk + carry
        // 末尾换行不产生一条空日志。
        if data.last == 10 { data.removeLast() }
        var lineEnd = data.count
        var index = data.count
        while index > 0 {
          index -= 1
          if data[index] == 10 {
            let lineStart = index + 1
            if let record = try? Self.decoder.decode(DiagnosticRecord.self, from: data.subdata(in: lineStart..<lineEnd)),
               category == nil || record.category == category {
              if result.count == maxRecords { return DiagnosticPage(records: result, next: next) }
              result.append(record)
              next = DiagnosticCursor(filename: file.lastPathComponent, offset: start + UInt64(lineStart))
            }
            lineEnd = index
          }
        }
        carry = data.subdata(in: 0..<lineEnd)
        end = start
        if start == 0,
           let record = try? Self.decoder.decode(DiagnosticRecord.self, from: carry),
           category == nil || record.category == category {
          if result.count == maxRecords { return DiagnosticPage(records: result, next: next) }
          result.append(record)
          next = DiagnosticCursor(filename: file.lastPathComponent, offset: 0)
        }
      }
    }
    return DiagnosticPage(records: result, next: nil)
  }

  private func logFiles() throws -> [URL] {
    guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
    return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
      .filter { $0.pathExtension == "jsonl" && $0.lastPathComponent.hasPrefix("诊断-") }
      .sorted { $0.lastPathComponent > $1.lastPathComponent }
  }
}
