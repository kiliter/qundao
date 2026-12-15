import Foundation

/// 统一校验外部模型服务的 HTTP / HTTPS Base URL（禁止内嵌凭据、查询参数与片段）。
public enum BaseURLValidator {
  public static func validate(_ rawBaseURL: String) throws -> URLComponents {
    let input = rawBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !input.isEmpty,
          !input.contains(where: { $0.isWhitespace }),
          let url = URLComponents(string: input),
          let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
          let host = url.host, !host.isEmpty,
          url.user == nil, url.password == nil,
          url.query == nil, url.fragment == nil else {
      throw AppFailure.message("请输入有效的 HTTP / HTTPS Base URL，不包含密钥、查询参数或片段")
    }
    return url
  }

  public static func trimmedPath(_ raw: String) -> String {
    var path = raw
    while path.hasSuffix("/") { path.removeLast() }
    return path
  }
}

/// OpenAI 风格 Responses API 共享传输与响应提取层（供微信群聊摘要 `CPAClient` 与邮件摘要 `MailAnalyzerClient` 复用）。
/// 严格遵守 `passiveOnly` 规则：仅在业务按需调用或用户手动拉取目录时执行单次 HTTP 请求，绝不后台定时探活。
public struct OpenAIResponsesTransport {
  public static let userAgent = "qundao/0.5"

  public struct ErrorPolicy: Sendable {
    public let serviceLabel: String
    public let rateLimitHint: String
    public let serverUnavailableHint: String

    public static let chatSummary = ErrorPolicy(
      serviceLabel: "摘要模型",
      rateLimitHint: "摘要任务会稍后重试",
      serverUnavailableHint: "摘要任务会自动重试"
    )

    public static let mailSummary = ErrorPolicy(
      serviceLabel: "邮件摘要模型",
      rateLimitHint: "请稍后重试",
      serverUnavailableHint: "请稍后重试"
    )
  }

  public let key: String
  public let baseURL: String
  public let session: URLSession
  public let trace: ((DiagnosticRecord) -> Void)?

  public init(
    key: String,
    baseURL: String,
    session: URLSession = .shared,
    trace: ((DiagnosticRecord) -> Void)? = nil
  ) {
    self.key = key
    self.baseURL = baseURL
    self.session = session
    self.trace = trace
  }

  public var trimmedKey: String {
    key.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 执行标准 GET 请求（例如手动拉取 `/models` 目录）。
  public func get(
    url: URL,
    timeout: TimeInterval = 30,
    errorPolicy: ErrorPolicy
  ) async throws -> Data {
    var req = URLRequest(url: url)
    req.timeoutInterval = timeout
    req.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
    req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
    return try await execute(req, errorPolicy: errorPolicy)
  }

  /// 发送 `store: false, stream: false` 的 Responses 请求，并在 `decode` 校验通过后才记录“完成”诊断事件。
  public func postAndDecode<T>(
    model: CatalogModel,
    instructions: String,
    userContent: String,
    reasoning: String,
    maxOutputTokens: Int,
    timeout: TimeInterval,
    errorPolicy: ErrorPolicy,
    traceStartEvent: String,
    traceSuccessEvent: String,
    traceFailureEvent: String,
    decode: (Data) throws -> T
  ) async throws -> T {
    var body: [String: Any] = [
      "model": model.id,
      "instructions": instructions,
      "input": [["role": "user", "content": userContent]],
      "store": false,
      "stream": false,
      "max_output_tokens": maxOutputTokens,
    ]
    let effort = reasoning.trimmingCharacters(in: .whitespacesAndNewlines)
    if !effort.isEmpty, model.reasoningLevels.isEmpty || model.reasoningLevels.contains(effort) {
      body["reasoning"] = ["effort": effort]
    }

    let endpoint = try SummaryConfiguration(baseURL: baseURL, model: model.id, reasoning: reasoning).responsesEndpoint()
    let secret = trimmedKey
    var req = URLRequest(url: endpoint)
    req.httpMethod = "POST"
    req.timeoutInterval = timeout
    req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
    req.httpBody = try JSONSerialization.data(withJSONObject: body)

    let traceID = UUID().uuidString
    let started = Date()
    var responseData: Data?
    var statusCode: Int?
    trace?(
      .model(
        category: .cpa,
        event: traceStartEvent,
        id: traceID,
        endpoint: endpoint,
        request: req.httpBody,
        started: started,
        key: secret
      )
    )
    do {
      let data = try await execute(req, errorPolicy: errorPolicy) {
        responseData = $0
        statusCode = $1
      }
      let result = try decode(data)
      trace?(
        .model(
          category: .cpa,
          event: traceSuccessEvent,
          id: traceID,
          endpoint: endpoint,
          request: req.httpBody,
          response: data,
          status: statusCode,
          started: started,
          key: secret
        )
      )
      return result
    } catch {
      trace?(
        .model(
          category: .cpa,
          event: traceFailureEvent,
          id: traceID,
          endpoint: endpoint,
          request: req.httpBody,
          response: responseData,
          status: statusCode,
          started: started,
          error: error.localizedDescription,
          key: secret
        )
      )
      throw error
    }
  }

  public func execute(
    _ req: URLRequest,
    errorPolicy: ErrorPolicy,
    received: ((Data, Int) -> Void)? = nil
  ) async throws -> Data {
    let (data, response) = try await session.data(for: req)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    received?(data, status)
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      let reason: String
      switch status {
      case 401, 403:
        reason = "请在连接与模型中检查密钥和模型权限"
      case 429:
        reason = "请求频率或额度受限，\(errorPolicy.rateLimitHint)"
      case 500...599:
        reason = "模型服务暂时不可用，\(errorPolicy.serverUnavailableHint)"
      default:
        reason = "请检查连接，或在运行日志中查看详情"
      }
      throw AppFailure.message("\(errorPolicy.serviceLabel)请求失败（\(status)）：\(reason)")
    }
    return data
  }

  /// 提取 Responses API 已完成响应的纯文本负载（兼容标准 `output_text`、代理 `text` 及顶层 `output_text`），并剥离 Markdown 代码块围栏。
  public static func extractCompletedOutputText(
    from data: Data,
    incompleteErrorMessage: String
  ) throws -> String {
    guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          root.string("status") == "completed" else {
      throw AppFailure.message(incompleteErrorMessage)
    }
    let output = root["output"] as? [[String: Any]] ?? []
    var text = output
      .flatMap { $0["content"] as? [[String: Any]] ?? [] }
      .filter {
        let type = $0.string("type")
        return type == "output_text" || type == "text"
      }
      .map { $0.string("text") }
      .joined()
    if text.isEmpty {
      text = root.string("output_text")
    }
    return stripMarkdownCodeFence(text)
  }

  /// 健壮剥离可选的 ``` / ```json 代码块围栏（兼容单行、两行、缩进闭合围栏、尾部空行与紧贴行尾的闭合 ```）。
  public static func stripMarkdownCodeFence(_ raw: String) -> String {
    var text = raw
      .replacingOccurrences(of: "\r\n", with: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.hasPrefix("```") else { return text }

    var lines = text.components(separatedBy: "\n")
    if lines.count == 1 {
      text = String(text.dropFirst(3))
      if text.lowercased().hasPrefix("json") {
        text = String(text.dropFirst(4))
      }
      if text.hasSuffix("```") {
        text = String(text.dropLast(3))
      }
      return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    lines.removeFirst()
    while let last = lines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
      lines.removeLast()
    }
    if let last = lines.last {
      let trimmedLast = last.trimmingCharacters(in: .whitespaces)
      if trimmedLast.hasPrefix("```") {
        lines.removeLast()
      } else if trimmedLast.hasSuffix("```") {
        lines[lines.count - 1] = String(trimmedLast.dropLast(3))
      }
    }
    return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }
}
