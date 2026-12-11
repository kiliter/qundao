import Foundation

/// Apple Mail 邮件待办独立持久化：~/Library/Application Support/Qundao/qundao_mail.sqlite。
public final class MailPersistence {
  public static let databaseName = "qundao_mail.sqlite"
  public let directory: URL

  private let lock = NSRecursiveLock()
  private var database: SQLiteDatabase?
  private static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return encoder
  }()
  private static let decoder = JSONDecoder()

  public init(directory: URL) {
    self.directory = directory
  }

  public var databaseURL: URL {
    directory.appendingPathComponent(Self.databaseName)
  }

  public func loadAll() throws -> [MailRecord] {
    lock.lock()
    defer { lock.unlock() }
    let db = try open()
    var records: [MailRecord] = []
    try db.run("SELECT payload FROM mail_records ORDER BY received_ms DESC, id ASC") { row in
      let blob = SQLiteDatabase.blob(row, 0)
      let record = try Self.decoder.decode(MailRecord.self, from: blob)
      records.append(record)
    }
    return records
  }

  public func processedMessageIDs() throws -> Set<String> {
    lock.lock()
    defer { lock.unlock() }
    let db = try open()
    var result = Set<String>()
    try db.run("SELECT id, message_id, normalized_message_id, account_name FROM mail_records") { row in
      let id = SQLiteDatabase.text(row, 0)
      let rawMessageID = SQLiteDatabase.text(row, 1).trimmingCharacters(in: .whitespacesAndNewlines)
      let normalized = SQLiteDatabase.text(row, 2)
      let accountName = SQLiteDatabase.text(row, 3)

      if !id.isEmpty {
        result.insert(id)
      }
      if !rawMessageID.isEmpty {
        result.insert(rawMessageID)
      }
      if !normalized.isEmpty {
        result.insert(normalized)
        result.insert("<\(normalized)>")
        result.insert("\(accountName)|\(normalized)")
      }
    }
    return result
  }

  public func upsert(_ record: MailRecord) throws {
    try upsertBatch([record])
  }

  public func upsertBatch(_ records: [MailRecord]) throws {
    lock.lock()
    defer { lock.unlock() }
    let db = try open()
    guard !records.isEmpty else {
      try restrictPermissions()
      return
    }

    let prepared: [(record: MailRecord, normalizedID: String, receivedMS: Int64, analyzedMS: Int64, payload: Data)] =
      try records.map { record in
        let payload = try Self.encoder.encode(record)
        let normalizedID = MailURLBuilder.normalizeMessageID(record.messageID)
        let receivedMS = try Self.epochMilliseconds(for: record.receivedAt)
        let analyzedMS = try Self.epochMilliseconds(for: record.analyzedAt)
        return (record, normalizedID, receivedMS, analyzedMS, payload)
      }

    try db.transaction {
      for item in prepared {
        try db.run(
          """
          INSERT INTO mail_records(
            id, message_id, normalized_message_id, account_name,
            category, notch_status, received_ms, analyzed_ms, payload
          ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(id) DO UPDATE SET
            message_id = excluded.message_id,
            normalized_message_id = excluded.normalized_message_id,
            account_name = excluded.account_name,
            category = excluded.category,
            notch_status = excluded.notch_status,
            received_ms = excluded.received_ms,
            analyzed_ms = excluded.analyzed_ms,
            payload = excluded.payload
          """,
          [
            .text(item.record.id),
            .text(item.record.messageID),
            .text(item.normalizedID),
            .text(item.record.accountName),
            .text(item.record.category),
            .text(item.record.lifecycleState.rawValue),
            .int(item.receivedMS),
            .int(item.analyzedMS),
            .blob(item.payload),
          ]
        )
      }
    }
    try restrictPermissions()
  }

  public func delete(id: String) throws {
    lock.lock()
    defer { lock.unlock() }
    let db = try open()
    try db.run("DELETE FROM mail_records WHERE id = ?", [.text(id)])
    try restrictPermissions()
  }

  // MARK: - 内部

  private func open() throws -> SQLiteDatabase {
    if let database {
      try restrictPermissions()
      return database
    }
    try FileManager.default.createDirectory(
      at: directory,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)

    let path = databaseURL.path
    if !FileManager.default.fileExists(atPath: path) {
      FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)

    let db = try SQLiteDatabase(path: path)
    try db.execute(
      """
      PRAGMA journal_mode = WAL;
      PRAGMA synchronous = FULL;
      CREATE TABLE IF NOT EXISTS mail_records (
        id TEXT PRIMARY KEY,
        message_id TEXT NOT NULL,
        normalized_message_id TEXT NOT NULL,
        account_name TEXT NOT NULL,
        category TEXT NOT NULL,
        notch_status TEXT NOT NULL,
        received_ms INTEGER NOT NULL,
        analyzed_ms INTEGER NOT NULL,
        payload BLOB NOT NULL
      );
      CREATE INDEX IF NOT EXISTS mail_records_received ON mail_records(received_ms DESC, id ASC);
      CREATE INDEX IF NOT EXISTS mail_records_msgid ON mail_records(normalized_message_id);
      """
    )
    try restrictPermissions()
    database = db
    return db
  }

  private static func epochMilliseconds(for date: Date) throws -> Int64 {
    let raw = (date.timeIntervalSince1970 * 1000.0).rounded()
    guard raw.isFinite, raw > Double(Int64.min), raw < Double(Int64.max) else {
      throw AppFailure.message("邮件时间戳超出有效范围")
    }
    return Int64(raw)
  }

  private func restrictPermissions() throws {
    let path = databaseURL.path
    if FileManager.default.fileExists(atPath: directory.path) {
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }
    for suffix in ["", "-wal", "-shm"] {
      let filePath = path + suffix
      if FileManager.default.fileExists(atPath: filePath) {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: filePath)
      }
    }
  }
}
