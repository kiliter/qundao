import Foundation
import XCTest
@testable import QundaoCore

/// 流式分块响应写入器（用于模拟 HTTP SSE 字节块推送）。
final class CoreTestURLStreamSink: @unchecked Sendable {
  private let deliverChunk: (Data) -> Void
  private let deliverHeader: (Int, [String: String]) -> Void

  init(
    deliverHeader: @escaping (Int, [String: String]) -> Void,
    deliverChunk: @escaping (Data) -> Void
  ) {
    self.deliverHeader = deliverHeader
    self.deliverChunk = deliverChunk
  }

  func sendHeader(statusCode: Int = 200, headers: [String: String] = ["Content-Type": "text/event-stream"]) {
    deliverHeader(statusCode, headers)
  }

  func sendChunk(_ data: Data) {
    deliverChunk(data)
  }

  func sendChunk(_ utf8: String) {
    deliverChunk(Data(utf8.utf8))
  }
}

/// `QundaoCoreTests` 统一线程安全 `URLProtocol` 测试桩：
/// - 读写均受 `NSLock` 保护，彻底消除静态闭包与 `URLSession` 后台加载队列间的数据竞争；
/// - 实例级 `finished` 锁保护，防止 `stopLoading()` 取消后重复回调 `URLProtocolClient`；
/// - 支持普通一次性 HTTP JSON/Data 响应与分块 SSE 流式响应。
final class CoreTestURLProtocol: URLProtocol {
  typealias SyncResponder = (URLRequest) throws -> (statusCode: Int, data: Data, headers: [String: String])
  typealias StreamResponder = (URLRequest, CoreTestURLStreamSink) throws -> Void

  private static let lock = NSLock()
  private static var _responder: SyncResponder?
  private static var _streamResponder: StreamResponder?
  private static var _recordedRequests: [URLRequest] = []

  private let instanceLock = NSLock()
  private var stopped = false

  static var recordedRequests: [URLRequest] {
    lock.withLock { _recordedRequests }
  }

  static var responder: SyncResponder? {
    get { lock.withLock { _responder } }
    set {
      lock.withLock {
        _responder = newValue
        if newValue != nil { _streamResponder = nil }
      }
    }
  }

  static var streamResponder: StreamResponder? {
    get { lock.withLock { _streamResponder } }
    set {
      lock.withLock {
        _streamResponder = newValue
        if newValue != nil { _responder = nil }
      }
    }
  }

  /// 便捷配置：返回 `(statusCode, Data)`，默认 `Content-Type: application/json`。
  static func setDataResponder(_ block: @escaping (URLRequest) throws -> (Int, Data)) {
    responder = { request in
      let (status, data) = try block(request)
      return (status, data, ["Content-Type": "application/json"])
    }
  }

  /// 便捷配置：固定 200 状态码返回 `Data`。
  static func setOKDataResponder(_ block: @escaping (URLRequest) throws -> Data) {
    setDataResponder { request in
      (200, try block(request))
    }
  }

  /// 便捷配置：返回 `(statusCode, JSON Dictionary)`。
  static func setJSONResponder(_ block: @escaping (URLRequest) throws -> (Int, [String: Any])) {
    setDataResponder { request in
      let (status, object) = try block(request)
      let data = try JSONSerialization.data(withJSONObject: object)
      return (status, data)
    }
  }

  static func reset() {
    lock.withLock {
      _responder = nil
      _streamResponder = nil
      _recordedRequests = []
    }
  }

  static func makeSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CoreTestURLProtocol.self]
    return URLSession(configuration: config)
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  private var isStopped: Bool {
    instanceLock.withLock { stopped }
  }

  override func startLoading() {
    let (syncHandler, streamHandler) = Self.lock.withLock { () -> (SyncResponder?, StreamResponder?) in
      Self._recordedRequests.append(request)
      return (Self._responder, Self._streamResponder)
    }

    guard let requestURL = request.url else {
      if !isStopped {
        client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      }
      return
    }

    if let streamHandler {
      var sentHeader = false
      let sink = CoreTestURLStreamSink(
        deliverHeader: { [weak self] status, headers in
          guard let self, !self.isStopped, !sentHeader else { return }
          sentHeader = true
          if let response = HTTPURLResponse(
            url: requestURL,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
          ) {
            self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
          }
        },
        deliverChunk: { [weak self] chunk in
          guard let self, !self.isStopped else { return }
          if !sentHeader {
            sentHeader = true
            if let response = HTTPURLResponse(
              url: requestURL,
              statusCode: 200,
              httpVersion: "HTTP/1.1",
              headerFields: ["Content-Type": "text/event-stream"]
            ) {
              self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            }
          }
          self.client?.urlProtocol(self, didLoad: chunk)
        }
      )
      do {
        try streamHandler(request, sink)
        if !isStopped {
          if !sentHeader,
             let response = HTTPURLResponse(
               url: requestURL,
               statusCode: 200,
               httpVersion: "HTTP/1.1",
               headerFields: ["Content-Type": "text/event-stream"]
             ) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
          }
          client?.urlProtocolDidFinishLoading(self)
        }
      } catch {
        if !isStopped {
          client?.urlProtocol(self, didFailWithError: error)
        }
      }
      return
    }

    guard let syncHandler else {
      if !isStopped {
        client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      }
      return
    }

    do {
      let (status, data, headers) = try syncHandler(request)
      guard !isStopped else { return }
      guard let response = HTTPURLResponse(
        url: requestURL,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: headers
      ) else {
        throw URLError(.badServerResponse)
      }
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
    } catch {
      if !isStopped {
        client?.urlProtocol(self, didFailWithError: error)
      }
    }
  }

  override func stopLoading() {
    instanceLock.withLock { stopped = true }
  }
}

/// 请求正文与 Responses API 响应信封公共测试工具（消除跨文件流读取重复与 `hasBytesAvailable` 截断风险）。
enum CoreTestHTTP {
  static func readBodyData(_ request: URLRequest) throws -> Data {
    if let body = request.httpBody {
      return body
    }
    guard let stream = request.httpBodyStream else {
      return Data()
    }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4_096)
    while true {
      let count = stream.read(&buffer, maxLength: buffer.count)
      if count < 0 {
        throw stream.streamError ?? AppFailure.message("读取测试请求 httpBodyStream 失败")
      }
      if count == 0 {
        break
      }
      data.append(buffer, count: count)
    }
    return data
  }

  static func readJSONObject(_ request: URLRequest) throws -> [String: Any] {
    let data = try readBodyData(request)
    return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  static func responsesEnvelopeData(outputText: String, status: String = "completed") throws -> Data {
    let payload: [String: Any] = [
      "status": status,
      "output": [
        [
          "type": "message",
          "content": [
            ["type": "output_text", "text": outputText]
          ],
        ]
      ],
    ]
    return try JSONSerialization.data(withJSONObject: payload)
  }
}
