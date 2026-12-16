import Foundation

/// 后台机能异常关注记录独立持久化：~/Library/Application Support/Qundao/qundao_pulse_alerts.sqlite。
public final class PulseAlertPersistence {
  public static let databaseName = "qundao_pulse_alerts.sqlite"
  public let directory: URL
  public let busyTimeoutMS: Int32

  private static let schema = """
    CREATE TABLE IF NOT EXISTS pulse_alert_records (
      id TEXT PRIMARY KEY,
      lifecycle_state TEXT NOT NULL,
      detected_ms INTEGER NOT NULL,
      updated_ms INTEGER NOT NULL,
      payload BLOB NOT NULL
    );
    CREATE INDEX IF NOT EXISTS pulse_alert_records_updated ON pulse_alert_records(updated_ms DESC, id ASC);
    """

  private let lock = NSRecursiveLock()
  private var database: SQLiteDatabase?
  private var walPermissionsRestricted = false
  private static let encoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    return encoder
  }()
  private static let decoder = JSONDecoder()

  public init(directory: URL, busyTimeoutMS: Int32 = 3000) {
    self.directory = directory
    self.busyTimeoutMS = busyTimeoutMS
  }

  public var databaseURL: URL {
    directory.appendingPathComponent(Self.databaseName)
  }

  public func loadAll() throws -> [PulseAlertRecord] {
    lock.lock()
    defer { lock.unlock() }
    let db = try open()
    var records: [PulseAlertRecord] = []
    try db.run("SELECT payload FROM pulse_alert_records ORDER BY updated_ms DESC, id ASC") { row in
      let blob = SQLiteDatabase.blob(row, 0)
      let record = try Self.decoder.decode(PulseAlertRecord.self, from: blob)
      records.append(record)
    }
    return records
  }

  public func upsert(_ record: PulseAlertRecord) throws {
    try upsertBatch([record])
  }

  public func upsertBatch(_ records: [PulseAlertRecord]) throws {
    lock.lock()
    defer { lock.unlock() }
    let db = try open()
    guard !records.isEmpty else { return }

    let prepared: [(record: PulseAlertRecord, detectedMS: Int64, updatedMS: Int64, payload: Data)] =
      try records.map { record in
        let payload = try Self.encoder.encode(record)
        let detectedMS = try SQLiteDatabase.epochMilliseconds(for: record.detectedAt, label: "机能告警时间戳")
        let updatedMS = try SQLiteDatabase.epochMilliseconds(for: record.updatedAt, label: "机能告警更新时间")
        return (record, detectedMS, updatedMS, payload)
      }

    let upsertSQL = """
      INSERT INTO pulse_alert_records(
        id, lifecycle_state, detected_ms, updated_ms, payload
      ) VALUES (?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        lifecycle_state = excluded.lifecycle_state,
        detected_ms = excluded.detected_ms,
        updated_ms = excluded.updated_ms,
        payload = excluded.payload
      """

    try db.transaction {
      for item in prepared {
        try db.run(
          upsertSQL,
          [
            .text(item.record.id),
            .text(item.record.lifecycleState.rawValue),
            .int(item.detectedMS),
            .int(item.updatedMS),
            .blob(item.payload),
          ]
        )
      }
    }
    ensureWALPermissionsRestrictedOnce()
  }

  public func delete(id: String) throws {
    try deleteBatch(ids: [id])
  }

  public func deleteBatch(ids: [String]) throws {
    lock.lock()
    defer { lock.unlock() }
    guard !ids.isEmpty else { return }
    let db = try open()
    try db.transaction {
      for id in ids {
        try db.run("DELETE FROM pulse_alert_records WHERE id = ?", [.text(id)])
      }
    }
    ensureWALPermissionsRestrictedOnce()
  }

  // MARK: - 内部

  private func open() throws -> SQLiteDatabase {
    if let database {
      return database
    }
    let db = try SQLiteDatabase.openProtectedWAL(
      at: databaseURL,
      busyTimeoutMS: busyTimeoutMS,
      schema: Self.schema
    )
    database = db
    return db
  }

  private func ensureWALPermissionsRestrictedOnce() {
    guard !walPermissionsRestricted else { return }
    try? SQLiteDatabase.restrictWALPermissions(at: databaseURL)
    walPermissionsRestricted = true
  }
}
