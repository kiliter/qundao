import Foundation
import Security

/// 旧版钥匙串只读迁移入口（2026-10-22 起配置与密钥统一由权限 0600 的 `~/.config/qundao/config.toml` 管理，不再写入钥匙串）。
struct KeychainStore {
  static let service = "cn.kiliter.qundao"

  static func get(_ account: String) -> String {
    let q: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var result: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data
    else { return "" }
    return String(data: data, encoding: .utf8) ?? ""
  }
}
