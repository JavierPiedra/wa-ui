import CSQLite
import Foundation

public struct WAError: Error, CustomStringConvertible {
  public let code: String
  public let description: String
  public init(_ code: String, _ description: String) {
    self.code = code
    self.description = description
  }
}
/// The one equivalence relation used for both local chat names and Accessibility
/// labels. Accessibility may surround an otherwise valid name with bidi marks.
public enum RecipientDisplayIdentity {
  private static let bidiMarks: Set<UInt32> = [
    0x200E, 0x200F, 0x2066, 0x2067, 0x2068, 0x2069,
    0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
  ]
  public static func normalized(_ value: String) -> String {
    value.unicodeScalars.filter { !bidiMarks.contains($0.value) }
      .map(String.init).joined()
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .precomposedStringWithCanonicalMapping
  }
}
public struct Chat: Codable, Equatable {
  public let id: Int64
  public let jid, name: String
  public init(id: Int64, jid: String, name: String) {
    self.id = id
    self.jid = jid
    self.name = name
  }
}
public struct Message: Codable, Equatable {
  public let id: Int64
  public let timestamp: Date
  public let fromSelf: Bool
  public let type: Int64
  public let senderMemberID: Int64?
  public let text: String?
}
public struct SendReceipt: Codable, Equatable {
  public let status: String
  public let requestID: String
  public let messageID: Int64?
  public let detail: String?
  public init(status: String, requestID: String, messageID: Int64? = nil, detail: String? = nil) {
    self.status = status
    self.requestID = requestID
    self.messageID = messageID
    self.detail = detail
  }
}
public enum Selector {
  case name(String)
  case jid(String)
}
public final class Store {
  private var db: OpaquePointer?
  public static var defaultPath: String {
    FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Group Containers/group.net.whatsapp.WhatsApp.shared/ChatStorage.sqlite"
    ).path
  }
  public init(path: String = Store.defaultPath) throws {
    guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK
    else {
      if let db { sqlite3_close(db) }
      self.db = nil
      throw WAError(
        "database_unavailable",
        "Cannot open WhatsApp local database read-only. Check app-data permission and sync.")
    }
    sqlite3_busy_timeout(db, 1200)
    guard sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil) == SQLITE_OK else {
      sqlite3_close(db)
      self.db = nil
      throw WAError("database_unavailable", "Cannot establish query-only connection.")
    }
    do {
      _ = try query("SELECT Z_PK,ZCONTACTJID,ZPARTNERNAME FROM ZWACHATSESSION LIMIT 0", []) { _ in
        true
      }
      _ = try query(
        "SELECT Z_PK,ZCHATSESSION,ZMESSAGEDATE,ZISFROMME,ZTEXT,ZMESSAGETYPE,ZGROUPMEMBER FROM ZWAMESSAGE LIMIT 0",
        []
      ) { _ in true }
    } catch {
      sqlite3_close(db)
      self.db = nil
      throw error
    }
  }
  deinit { if let db { sqlite3_close(db) } }
  private enum Bind {
    case text(String)
    case int(Int64)
    case real(Double)
  }
  private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
  private func query<T>(_ sql: String, _ args: [Bind], _ map: (OpaquePointer) -> T) throws -> [T] {
    var st: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let s = st else {
      throw WAError("database_query_failed", "Local schema unavailable or SQL prepare failed.")
    }
    defer { sqlite3_finalize(s) }
    for (i, a) in args.enumerated() {
      let j = Int32(i + 1)
      let rc: Int32
      switch a {
      case .text(let v):
        guard let count = Int32(exactly: v.utf8.count) else {
          throw WAError("database_query_failed", "Text parameter is too large.")
        }
        rc = v.utf8CString.withUnsafeBufferPointer {
          sqlite3_bind_text(s, j, $0.baseAddress, count, Self.transient)
        }
      case .int(let v): rc = sqlite3_bind_int64(s, j, v)
      case .real(let v): rc = sqlite3_bind_double(s, j, v)
      }
      guard rc == SQLITE_OK else { throw WAError("database_query_failed", "Could not bind query.") }
    }
    var out: [T] = []
    while true {
      let rc = sqlite3_step(s)
      if rc == SQLITE_ROW {
        out.append(map(s))
      } else if rc == SQLITE_DONE {
        return out
      } else {
        throw WAError(
          "database_query_failed", "Database read failed or is busy; do not treat as no messages.")
      }
    }
  }
  private func str(_ s: OpaquePointer, _ col: Int32) -> String? {
    guard sqlite3_column_type(s, col) != SQLITE_NULL, let p = sqlite3_column_text(s, col) else {
      return nil
    }
    let length = Int(sqlite3_column_bytes(s, col))
    return String(decoding: UnsafeBufferPointer(start: p, count: length), as: UTF8.self)
  }
  private func chat(_ s: OpaquePointer) -> Chat {
    Chat(id: sqlite3_column_int64(s, 0), jid: str(s, 1) ?? "", name: str(s, 2) ?? "")
  }
  public func resolve(_ selector: Selector) throws -> Chat {
    let wherePart: String
    let argument: String
    switch selector {
    case .name(let n):
      wherePart = "ZPARTNERNAME=?"
      argument = n
    case .jid(let j):
      wherePart = "ZCONTACTJID=?"
      argument = j
    }
    guard !argument.isEmpty, !argument.utf8.contains(0) else {
      throw WAError("invalid_target", "A nonempty exact name or JID is required.")
    }
    let rows = try query(
      "SELECT Z_PK,ZCONTACTJID,ZPARTNERNAME FROM ZWACHATSESSION WHERE \(wherePart) LIMIT 2",
      [.text(argument)], chat)
    guard rows.count == 1 else {
      throw WAError(
        rows.isEmpty ? "chat_not_found" : "ambiguous_chat",
        "Exact selector must match one chat; use a stable JID.")
    }
    guard !rows[0].jid.isEmpty, !rows[0].name.isEmpty else {
      throw WAError("invalid_target", "Chat identity is incomplete.")
    }
    return rows[0]
  }
  public func requireUniqueName(_ c: Chat) throws {
    let key = RecipientDisplayIdentity.normalized(c.name)
    guard !key.isEmpty, !c.name.utf8.contains(0), !c.jid.isEmpty,
      !c.jid.utf8.contains(0)
    else {
      throw WAError("invalid_target", "Chat identity cannot be verified through Accessibility.")
    }
    // SQL BINARY equality is narrower than Accessibility label equality. Check
    // the entire local name namespace using exactly the same equivalence as the
    // UI, including names not currently visible in the chat list.
    let rows = try query(
      "SELECT Z_PK,ZCONTACTJID,ZPARTNERNAME FROM ZWACHATSESSION WHERE ZPARTNERNAME IS NOT NULL",
      [], chat)
    // A malformed NUL-containing name might be truncated by the client; refuse
    // to guess how the UI represents it.
    guard !rows.contains(where: { $0.name.utf8.contains(0) }) else {
      throw WAError("ambiguous_ui_target", "A malformed local chat name prevents UI verification.")
    }
    let matches = rows.filter { RecipientDisplayIdentity.normalized($0.name) == key }
    guard matches.count == 1, matches[0].id == c.id,
      matches[0].jid.utf8.elementsEqual(c.jid.utf8),
      matches[0].name.utf8.elementsEqual(c.name.utf8)
    else {
      throw WAError(
        "ambiguous_ui_target", "The visible name does not uniquely map to the intended JID.")
    }
  }
  private func message(_ s: OpaquePointer) -> Message {
    Message(
      id: sqlite3_column_int64(s, 0),
      timestamp: Date(timeIntervalSince1970: sqlite3_column_double(s, 1) + 978_307_200),
      fromSelf: sqlite3_column_int(s, 2) == 1, type: sqlite3_column_int64(s, 3),
      senderMemberID: sqlite3_column_type(s, 4) == SQLITE_NULL ? nil : sqlite3_column_int64(s, 4),
      text: str(s, 5))
  }
  public func read(_ c: Chat, after: Int64? = nil, limit: Int = 20) throws -> [Message] {
    guard (1...100).contains(limit), after.map({ $0 >= 0 }) ?? true else {
      throw WAError("invalid_range", "limit must be 1...100; after must be nonnegative.")
    }
    let cols =
      "SELECT m.Z_PK,m.ZMESSAGEDATE,m.ZISFROMME,m.ZMESSAGETYPE,m.ZGROUPMEMBER,m.ZTEXT FROM ZWAMESSAGE m JOIN ZWACHATSESSION c ON c.Z_PK=m.ZCHATSESSION WHERE c.ZCONTACTJID=? AND c.Z_PK=?"
    var args: [Bind] = [.text(c.jid), .int(c.id)]
    var sql = cols
    if let after {
      sql += " AND m.Z_PK>? ORDER BY m.Z_PK ASC LIMIT ?"
      args.append(.int(after))
    } else {
      sql += " ORDER BY m.Z_PK DESC LIMIT ?"
    }
    args.append(.int(Int64(limit)))
    let rows = try query(sql, args, message)
    return after == nil ? Array(rows.reversed()) : rows
  }
  public func baseline(_ c: Chat) throws -> Int64 { try read(c, limit: 1).last?.id ?? 0 }
  public func matchingAfter(_ c: Chat, id: Int64, text: String) throws -> [Int64] {
    try query(
      "SELECT m.Z_PK FROM ZWAMESSAGE m JOIN ZWACHATSESSION c ON c.Z_PK=m.ZCHATSESSION WHERE c.ZCONTACTJID=? AND c.Z_PK=? AND m.Z_PK>? AND m.ZISFROMME=1 AND m.ZTEXT=? ORDER BY m.Z_PK LIMIT 2",
      [.text(c.jid), .int(c.id), .int(id), .text(text)]
    ) { sqlite3_column_int64($0, 0) }
  }
  public func recentDuplicate(
    _ c: Chat, text: String, since: Date = Date().addingTimeInterval(-120)
  ) throws -> Bool {
    !(try query(
      "SELECT m.Z_PK FROM ZWAMESSAGE m JOIN ZWACHATSESSION c ON c.Z_PK=m.ZCHATSESSION WHERE c.ZCONTACTJID=? AND c.Z_PK=? AND m.ZISFROMME=1 AND m.ZTEXT=? AND m.ZMESSAGEDATE>=? LIMIT 1",
      [.text(c.jid), .int(c.id), .text(text), .real(since.timeIntervalSince1970 - 978_307_200)]
    ) { sqlite3_column_int64($0, 0) }).isEmpty
  }
}
