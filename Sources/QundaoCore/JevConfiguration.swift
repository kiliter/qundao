import Foundation

public enum JevAPI: String, Codable, CaseIterable, Sendable {
  case decisions, systemOne
  public var title: String { self == .decisions ? "Decisions API" : "System One API" }
}

public struct JevConfiguration: Equatable, Sendable {
  public var baseURL: String
  public var api: JevAPI
  public var model: String

  public static let openRouter = JevConfiguration(
    baseURL: "https://openrouter.ai/api",
    api: .decisions,
    model: "~typesafe/jev-latest"
  )
  public static let typeSafe = JevConfiguration(
    baseURL: "https://api.typesafe.ai/v1",
    api: .systemOne,
    model: "jev-latest"
  )

  public init(baseURL: String, api: JevAPI, model: String) {
    self.baseURL = baseURL
    self.api = api
    self.model = model
  }

  public func endpoint() throws -> URL {
    var url = try BaseURLValidator.validate(baseURL)
    guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw AppFailure.message("请填写 Jev 模型名称")
    }
    let host = url.host ?? ""
    var path = BaseURLValidator.trimmedPath(url.path)
    if path.hasSuffix("/systemone") || path.hasSuffix("/decisions") {
      guard (api == .systemOne && path.hasSuffix("/systemone"))
        || (api == .decisions && path.hasSuffix("/decisions")) else {
        throw AppFailure.message("完整接口地址与所选协议不一致，请检查协议")
      }
    } else if host.lowercased() == "openrouter.ai", ["", "/api", "/api/v1"].contains(path) {
      path = api == .decisions ? "/api/alpha/decisions" : "/api/v1/systemone"
    } else {
      path += api == .decisions ? "/alpha/decisions" : "/systemone"
    }
    url.path = path
    guard let result = url.url else { throw AppFailure.message("决策服务地址无效") }
    return result
  }
}
