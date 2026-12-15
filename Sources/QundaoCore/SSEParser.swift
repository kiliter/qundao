import Foundation

public struct SSEEvent: Equatable, Sendable {
  public var event: String
  public var data: String
  public var id: String?

  public init(event: String, data: String, id: String? = nil) {
    self.event = event
    self.data = data
    self.id = id
  }
}

/// 按行解析 Server-Sent Events（空行触发事件派发）。
public struct SSEParser: Sendable {
  private var event = "message"
  private var data: [String] = []
  private var id: String?

  public init() {}

  public mutating func consume(_ line: String) -> SSEEvent? {
    if line.isEmpty {
      defer {
        event = "message"
        data.removeAll(keepingCapacity: false)
        id = nil
      }
      return data.isEmpty ? nil : SSEEvent(event: event, data: data.joined(separator: "\n"), id: id)
    }
    if line.hasPrefix(":") { return nil }
    let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    let field = String(parts[0])
    var value = parts.count > 1 ? String(parts[1]) : ""
    if value.hasPrefix(" ") { value.removeFirst() }
    switch field {
    case "event":
      event = value
    case "data":
      data.append(value)
    case "id":
      // W3C SSE 规范：id 字段不得包含 NUL 字符
      if !value.contains("\0") { id = value }
    default:
      break
    }
    return nil
  }
}

/// 面向原始字节流的 W3C SSE 帧解析器。
///
/// Apple Foundation 的 `URLSession.AsyncBytes.lines` 会自动跳过空行 `""`，
/// 导致依赖空行作为帧边界的 SSE 永远无法派发事件。本解析器直接按 `\r\n` / `\n` / `\r`
/// 切分字节流并完整保留空行分隔符，同时限制单事件最大缓冲字节以防异常流耗尽内存。
public struct SSEByteParser: Sendable {
  public let maxEventBytes: Int
  private var lineParser = SSEParser()
  private var lineBuffer = Data()
  private var accumulatedEventBytes = 0
  private var pendingCR = false
  private var atStreamStart = true

  public init(maxEventBytes: Int = 4 * 1024 * 1024) {
    self.maxEventBytes = max(1024, maxEventBytes)
  }

  /// 消费单个字节；若当前字节闭合了一帧完整 SSE 事件则立即返回。
  public mutating func consume(_ byte: UInt8) throws -> SSEEvent? {
    if pendingCR {
      pendingCR = false
      if byte == 0x0A {
        // \r\n 的后半部分已在收到 \r 时切行，此处不再重复产生空行
        return nil
      }
    }

    if byte == 0x0D {
      pendingCR = true
      return flushCurrentLine()
    }
    if byte == 0x0A {
      return flushCurrentLine()
    }

    if accumulatedEventBytes + lineBuffer.count + 1 > maxEventBytes {
      lineBuffer.removeAll(keepingCapacity: false)
      accumulatedEventBytes = 0
      lineParser = SSEParser()
      throw AppFailure.message("SSE 单个推送事件超过大小上限，正在重连")
    }
    lineBuffer.append(byte)
    return nil
  }

  /// 批量消费一段字节序列，返回期间闭合的全部 SSE 事件。
  public mutating func consume<S: Sequence>(_ bytes: S) throws -> [SSEEvent] where S.Element == UInt8 {
    var events: [SSEEvent] = []
    for byte in bytes {
      if let event = try consume(byte) {
        events.append(event)
      }
    }
    return events
  }

  private mutating func flushCurrentLine() -> SSEEvent? {
    var rawLine = lineBuffer
    lineBuffer.removeAll(keepingCapacity: true)

    if atStreamStart {
      atStreamStart = false
      // W3C SSE 规范：剥离流首可选的 UTF-8 BOM (EF BB BF)
      if rawLine.count >= 3, rawLine[0] == 0xEF, rawLine[1] == 0xBB, rawLine[2] == 0xBF {
        rawLine.removeFirst(3)
      }
    }

    if rawLine.isEmpty {
      accumulatedEventBytes = 0
      return lineParser.consume("")
    }

    accumulatedEventBytes += rawLine.count + 1
    let line = String(decoding: rawLine, as: UTF8.self)
    return lineParser.consume(line)
  }
}
