import Foundation

public struct SummaryConfiguration: Codable, Equatable, Sendable {
  public static let defaultBaseURL = "https://api.openai.com/v1"
  /// 仅用于兼容未写入 base_url 的旧版 config.toml 平滑迁移，不再硬编码或附加私有目录参数。
  public static let legacyCPABaseURL = "https://cpa.bgp.kiliter.cn/v1"
  public static let defaultModel = "gpt-5.4"
  public static let openAI = SummaryConfiguration(baseURL: defaultBaseURL, model: defaultModel, reasoning: "")

  public var baseURL: String
  public var model: String
  public var reasoning: String

  public init(baseURL: String = defaultBaseURL, model: String = defaultModel, reasoning: String = "") {
    self.baseURL = baseURL
    self.model = model
    self.reasoning = reasoning
  }

  private func validatedComponents() throws -> URLComponents {
    let input = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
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

  private static func trimmedPath(_ raw: String) -> String {
    var path = raw
    while path.hasSuffix("/") { path.removeLast() }
    return path
  }

  public func responsesEndpoint() throws -> URL {
    var url = try validatedComponents()
    var path = Self.trimmedPath(url.path)
    if path.hasSuffix("/responses") {
      // 保留完整端点，仅去掉多余尾部斜杠。
    } else if path.hasSuffix("/models") {
      // 与 modelsEndpoint() 对称：误填 /models 时替换为同级 /responses。
      path = String(path.dropLast("/models".count)) + "/responses"
    } else if path.isEmpty {
      path = "/v1/responses"
    } else {
      path += "/responses"
    }
    url.path = path
    guard let result = url.url else { throw AppFailure.message("摘要服务地址无效") }
    return result
  }

  public func modelsEndpoint() throws -> URL {
    var url = try validatedComponents()
    var path = Self.trimmedPath(url.path)
    if path.hasSuffix("/responses") {
      path = String(path.dropLast("/responses".count)) + "/models"
    } else if path.hasSuffix("/models") {
      // 已是模型目录端点，保持规范化结果。
    } else if path.isEmpty {
      path = "/v1/models"
    } else {
      path += "/models"
    }
    url.path = path
    guard let result = url.url else { throw AppFailure.message("模型目录地址无效") }
    return result
  }
}

public struct CatalogModel: Codable, Identifiable, Hashable, Sendable {
  public var id: String
  public var name: String
  public var context: Int?
  public var maxContext: Int?
  public var outputLimit: Int?
  public var effectivePercent: Int
  public var reasoningLevels: [String]
  public var defaultReasoning: String?
  public var native: Bool
  public var inputBudget: Int {
    let window = max(0, context ?? 16384), percent = min(100, max(1, effectivePercent))
    // 目录为外部输入；先除再合并余数，避免超大上下文乘百分比造成整数溢出。
    let effective = window / 100 * percent + (window % 100) * percent / 100
    return max(512, min(24000, effective - min(max(0, outputLimit ?? 4096), 4096) - 2000))
  }

  public static func fallback(id: String) -> CatalogModel {
    let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolved = trimmed.isEmpty ? id : trimmed
    return CatalogModel(
      id: resolved,
      name: resolved,
      context: nil,
      maxContext: nil,
      outputLimit: nil,
      effectivePercent: 95,
      reasoningLevels: [],
      defaultReasoning: nil,
      native: false
    )
  }
}

public enum ModelCatalog {
  public static let baseURL = URL(string: SummaryConfiguration.defaultBaseURL)!
  public static let catalogURL = URL(string: "\(SummaryConfiguration.defaultBaseURL)/models")!

  public static func requestURL(baseURL: String = SummaryConfiguration.defaultBaseURL) throws -> URL {
    try SummaryConfiguration(baseURL: baseURL, model: "", reasoning: "").modelsEndpoint()
  }

  public static func parse(_ data: Data) throws -> [CatalogModel] {
    guard data.count < 8 * 1024 * 1024,
      let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    else { throw AppFailure.message("模型目录过大或格式错误") }
    let rows: [[String: Any]]
    let native: Bool
    if let standardRows = root["data"] as? [[String: Any]] {
      rows = standardRows
      native = false
    } else if let nativeRows = root["models"] as? [[String: Any]] {
      rows = nativeRows
      native = true
    } else {
      throw AppFailure.message("模型目录缺少 data 或 models 字段")
    }
    var seen = Set<String>()
    let models = rows.compactMap { row -> CatalogModel? in
      let id: String
      if native {
        let slug = row.string("slug")
        id = slug.isEmpty ? row.string("id") : slug
      } else {
        id = row.string("id")
      }
      guard !id.isEmpty, row.string("visibility") != "hide", row.string("visibility") != "hidden",
        row["supported_in_api"] as? Bool != false, seen.insert(id).inserted
      else { return nil }
      let context = row.int("context_window")
      let maxContext = row.int("max_context_window")
      let output = row.int("max_tokens")
      let levels = (row["supported_reasoning_levels"] as? [[String: Any]] ?? []).map {
        $0.string("effort")
      }.filter { !$0.isEmpty }
      return CatalogModel(
        id: id, name: row.string("display_name").isEmpty ? id : row.string("display_name"),
        context: context > 0 ? context : nil, maxContext: maxContext > 0 ? maxContext : nil,
        outputLimit: output > 0 ? output : nil,
        effectivePercent: min(100, max(1, row["effective_context_window_percent"] as? Int ?? 95)),
        reasoningLevels: levels, defaultReasoning: row["default_reasoning_level"] as? String,
        native: native)
    }
    guard !models.isEmpty else { throw AppFailure.message("模型目录为空") }
    return models
  }
}
