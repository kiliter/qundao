import Foundation
import SQLite3

/// 系统自带 SQLite 的轻量高性能封装：统一安全 WAL 建库、预编译语句缓存、参数绑定与原子事务。
/// 采用 `SQLITE_OPEN_NOMUTEX`，调用方应保证单线程使用或由外部互斥锁保护。
final class SQLiteDatabase {
  private var handle: OpaquePointer?
  private var statements: [String: OpaquePointer] = [:]
  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

  init(path: String, busyTimeoutMS: Int32 = 3000) throws {
    guard sqlite3_open_v2(
      path,
      &handle,
      SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX,
      nil
    ) == SQLITE_OK else {
      let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "未知错误"
      sqlite3_close(handle)
      handle = nil
      throw AppFailure.message("本地数据库无法打开：\(message)")
    }
    sqlite3_busy_timeout(handle, max(0, busyTimeoutMS))
  }

  convenience init(url: URL, busyTimeoutMS: Int32 = 3000) throws {
    try self.init(path: url.path, busyTimeoutMS: busyTimeoutMS)
  }

  deinit {
    for statement in statements.values {
      sqlite3_finalize(statement)
    }
    statements.removeAll()
    sqlite3_close(handle)
  }

  var errorMessage: String {
    handle.map { String(cString: sqlite3_errmsg($0)) } ?? "数据库未打开"
  }

  /// 统一创建/打开 0700 目录与 0600 WAL 数据库，设置 `synchronous = FULL` 并收敛已有 `-wal/-shm` 权限。
  static func openProtectedWAL(
    at databaseURL: URL,
    busyTimeoutMS: Int32 = 3000,
    schema: String
  ) throws -> SQLiteDatabase {
    let directory = databaseURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(
      at: directory,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    // 备份恢复可能带回较宽权限，打开既有数据时重新收敛为仅当前用户可访问。
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

    let path = databaseURL.path
    if !FileManager.default.fileExists(atPath: path) {
      FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)

    let db = try SQLiteDatabase(path: path, busyTimeoutMS: busyTimeoutMS)
    try db.execute(
      """
      PRAGMA journal_mode = WAL;
      PRAGMA synchronous = FULL;
      \(schema)
      """
    )
    try restrictWALPermissions(at: databaseURL)
    return db
  }

  /// 收敛 WAL 附属文件权限为 0600（仅在建库或首次写入生成 WAL 文件后按需调用，避免常规读写重复 chmod）。
  static func restrictWALPermissions(at databaseURL: URL) throws {
    let path = databaseURL.path
    for suffix in ["-wal", "-shm"] {
      let target = path + suffix
      if FileManager.default.fileExists(atPath: target) {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target)
      }
    }
  }

  /// 将 Date 安全转换为毫秒级整数时间戳，拦截 NaN / Infinity 越界值。
  static func epochMilliseconds(for date: Date, label: String = "时间戳") throws -> Int64 {
    let raw = (date.timeIntervalSince1970 * 1000.0).rounded()
    guard raw.isFinite, raw > Double(Int64.min), raw < Double(Int64.max) else {
      throw AppFailure.message("\(label)超出有效范围")
    }
    return Int64(raw)
  }

  func execute(_ sql: String) throws {
    guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
      throw AppFailure.message("本地数据库执行失败：\(errorMessage)")
    }
  }

  enum Value {
    case text(String)
    case blob(Data)
    case int(Int64)
    case double(Double)
    case null
  }

  /// 执行一条带参数的语句（自动复用空闲的预编译 `sqlite3_stmt`）；有结果行时逐行回调。
  func run(_ sql: String, _ values: [Value] = [], row: ((OpaquePointer) throws -> Void)? = nil) throws {
    let statement: OpaquePointer
    let ownsTemporaryStatement: Bool

    if let cached = statements[sql], sqlite3_stmt_busy(cached) == 0 {
      statement = cached
      ownsTemporaryStatement = false
    } else {
      var prepared: OpaquePointer?
      guard sqlite3_prepare_v2(handle, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
        throw AppFailure.message("本地数据库语句无效：\(errorMessage)")
      }
      statement = prepared
      if statements[sql] == nil {
        statements[sql] = prepared
        ownsTemporaryStatement = false
      } else {
        // 极罕见的同一 SQL 嵌套重入：使用一次性语句，退出时直接 finalize
        ownsTemporaryStatement = true
      }
    }

    defer {
      if ownsTemporaryStatement {
        sqlite3_finalize(statement)
      } else {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
      }
    }

    for (offset, value) in values.enumerated() {
      let index = Int32(offset + 1)
      let bindResult: Int32
      switch value {
      case .text(let text):
        bindResult = sqlite3_bind_text(statement, index, text, -1, Self.transient)
      case .blob(let data):
        bindResult = data.withUnsafeBytes {
          sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), Self.transient)
        }
      case .int(let number):
        bindResult = sqlite3_bind_int64(statement, index, number)
      case .double(let number):
        bindResult = sqlite3_bind_double(statement, index, number)
      case .null:
        bindResult = sqlite3_bind_null(statement, index)
      }
      guard bindResult == SQLITE_OK else {
        throw AppFailure.message("本地数据库参数绑定失败：\(errorMessage)")
      }
    }

    while true {
      let result = sqlite3_step(statement)
      if result == SQLITE_DONE { return }
      guard result == SQLITE_ROW else {
        throw AppFailure.message("本地数据库写入失败：\(errorMessage)")
      }
      try row?(statement)
    }
  }

  /// 整体成功才提交；任一步失败回滚，磁盘保持上一次提交的状态。
  func transaction(_ body: () throws -> Void) throws {
    try execute("BEGIN IMMEDIATE")
    do {
      try body()
      try execute("COMMIT")
    } catch {
      try? execute("ROLLBACK")
      throw error
    }
  }

  static func text(_ statement: OpaquePointer, _ column: Int32) -> String {
    sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
  }

  static func blob(_ statement: OpaquePointer, _ column: Int32) -> Data {
    guard let bytes = sqlite3_column_blob(statement, column) else { return Data() }
    return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, column)))
  }

  static func int(_ statement: OpaquePointer, _ column: Int32) -> Int64 {
    sqlite3_column_int64(statement, column)
  }
}
