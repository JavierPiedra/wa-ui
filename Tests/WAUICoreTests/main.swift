import CSQLite
import Darwin
import Foundation
import WAUICore

var count = 0
func check(_ value: @autoclosure () throws -> Bool, file: StaticString = #file, line: UInt = #line)
{
  count += 1
  if (try? value()) != true { fatalError("Assertion failed at \(file):\(line)") }
}
func equal<T: Equatable>(
  _ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, file: StaticString = #file,
  line: UInt = #line
) { check(try a() == b(), file: file, line: line) }
func throwsError<T>(
  _ expression: @autoclosure () throws -> T, file: StaticString = #file, line: UInt = #line
) {
  count += 1
  do {
    _ = try expression()
    fatalError("Expected failure at \(file):\(line)")
  } catch {}
}

func throwsCode<T>(
  _ expected: String, _ expression: @autoclosure () throws -> T,
  file: StaticString = #file, line: UInt = #line
) {
  count += 1
  do {
    _ = try expression()
    fatalError("Expected \(expected) at \(file):\(line)")
  } catch let error as WAError {
    if error.code != expected {
      fatalError("Expected \(expected), got \(error.code) at \(file):\(line)")
    }
  } catch {
    fatalError("Unexpected error at \(file):\(line)")
  }
}

final class WAUITests {
  let target = Chat(id: 1, jid: "123@g.us", name: "Synthetic group")
  final class MockStore: SendStore {
    var duplicates = false
    var unique = true
    var matches: [Int64] = [42]
    var identityChecks = 0
    var invalidateAt: Int?
    func requireUniqueName(_ chat: Chat) throws {
      identityChecks += 1
      if !unique || identityChecks == invalidateAt {
        throw WAError("ambiguous_ui_target", "ambiguous")
      }
    }
    func baseline(_ chat: Chat) throws -> Int64 { 10 }
    func recentDuplicate(_ chat: Chat, text: String, since: Date) throws -> Bool { duplicates }
    func matchingAfter(_ chat: Chat, id: Int64, text: String) throws -> [Int64] { matches }
  }
  final class MockUI: SenderUI {
    var presses = 0
    var ready = true
    var errorOnPress = false
    var opened = 0
    var prepared = 0
    var onOpen: (() throws -> Void)?
    var onPrepare: (() throws -> Void)?
    func open(_ chat: Chat) throws { opened += 1; try onOpen?() }
    func prepare(_ chat: Chat, text: String) throws { prepared += 1; try onPrepare?() }
    func assertReady(_ chat: Chat, text: String) throws {
      if !ready { throw WAError("wrong_chat", "wrong target") }
    }
    func pressSendOnce() throws {
      presses += 1
      if errorOnPress { throw WAError("uncertain", "uncertain") }
    }
  }
  final class MockLedger: AttemptLedger {
    var used = Set<String>()
    var onReserve: (() throws -> Void)?
    func checkUnused(_ id: String) throws {
      if used.contains(id) { throw WAError("already_attempted", "already attempted") }
    }
    func reserve(_ id: String) throws {
      try checkUnused(id)
      used.insert(id)
      try onReserve?()
    }
  }
  func testSuccessAndReplay() {
    let s = MockStore()
    let u = MockUI()
    let l = MockLedger()
    let a = Sender(store: s, ui: u, ledger: l, pause: { _ in })
    let x = try! a.send(chat: target, text: "synthetic", requestID: "r1")
    equal(x.status, "recorded_locally")
    equal(x.messageID, 42)
    equal(u.presses, 1)
    throwsError(try a.send(chat: target, text: "synthetic", requestID: "r1"))
    equal(u.presses, 1)
  }
  func testWrongRecipientNeverPresses() {
    let s = MockStore()
    let u = MockUI()
    let l = MockLedger()
    u.ready = false
    throwsError(
      try Sender(store: s, ui: u, ledger: l, pause: { _ in }).send(
        chat: target, text: "hello", requestID: "x"))
    equal(u.presses, 0)
    check(l.used.isEmpty)
  }
  func testAmbiguousNameAndDuplicatePreventUI() {
    let s = MockStore()
    let u = MockUI()
    let l = MockLedger()
    let a = Sender(store: s, ui: u, ledger: l, pause: { _ in })
    s.unique = false
    throwsError(try a.send(chat: target, text: "x", requestID: "a"))
    s.unique = true
    s.duplicates = true
    throwsError(try a.send(chat: target, text: "x", requestID: "b"))
    equal(u.opened, 0)
  }
  func testUncertainNeverRetries() {
    let s = MockStore()
    let u = MockUI()
    let l = MockLedger()
    s.matches = []
    u.errorOnPress = true
    let a = Sender(store: s, ui: u, ledger: l, pause: { _ in })
    let x = try! a.send(chat: target, text: "a", requestID: "x", maxPolls: 3)
    equal(x.status, "indeterminate")
    equal(u.presses, 1)
    throwsError(try a.send(chat: target, text: "a", requestID: "x"))
    equal(u.presses, 1)
  }
  func testMultipleMatchesIndeterminate() {
    let s = MockStore()
    let u = MockUI()
    let l = MockLedger()
    s.matches = [11, 12]
    let x = try! Sender(store: s, ui: u, ledger: l, pause: { _ in }).send(
      chat: target, text: "a", requestID: "x")
    equal(x.status, "indeterminate")
    equal(u.presses, 1)
  }
  func testEquivalentDBNamesFailBeforeUI() throws {
    // Every pair looks equivalent to the production Accessibility adapter.
    // The stable JID lookup alone must not authorize dispatch.
    let pairs = [
      ("Synthetic team", "Synthetic team\u{200E}"),
      ("Synthetic team", "  Synthetic team  "),
      ("Caf\u{00E9}", "Cafe\u{0301}"),
      ("Synthetic team", "\u{2067}Synthetic team\u{2069}"),
      ("Synthetic team", "Synthetic team"),
    ]
    for (first, second) in pairs {
      let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
      defer { try? FileManager.default.removeItem(atPath: path) }
      var d: OpaquePointer?
      equal(sqlite3_open(path, &d), SQLITE_OK)
      equal(sqlite3_exec(d, """
        CREATE TABLE ZWACHATSESSION(Z_PK INTEGER,ZCONTACTJID TEXT,ZPARTNERNAME TEXT);
        CREATE TABLE ZWAMESSAGE(Z_PK INTEGER,ZCHATSESSION INTEGER,ZMESSAGEDATE REAL,ZISFROMME INTEGER,ZTEXT TEXT,ZMESSAGETYPE INTEGER,ZGROUPMEMBER INTEGER);
        """, nil, nil, nil), SQLITE_OK)
      var stmt: OpaquePointer?
      equal(sqlite3_prepare_v2(d, "INSERT INTO ZWACHATSESSION VALUES(?,?,?)", -1, &stmt, nil), SQLITE_OK)
      let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
      for (index, name) in [first, second].enumerated() {
        equal(sqlite3_bind_int64(stmt, 1, Int64(index + 1)), SQLITE_OK)
        equal(sqlite3_bind_text(stmt, 2, "synthetic-\(index)@g.us", -1, transient), SQLITE_OK)
        equal(sqlite3_bind_text(stmt, 3, name, -1, transient), SQLITE_OK)
        equal(sqlite3_step(stmt), SQLITE_DONE)
        equal(sqlite3_reset(stmt), SQLITE_OK)
      }
      sqlite3_finalize(stmt)
      sqlite3_close(d)
      let db = try Store(path: path)
      for index in 0...1 {
        let c = try db.resolve(.jid("synthetic-\(index)@g.us"))
        let u = MockUI()
        let l = MockLedger()
        throwsCode("ambiguous_ui_target", try Sender(store: db, ui: u, ledger: l, pause: { _ in }).send(
          chat: c, text: "synthetic text", requestID: "collision-\(index)"))
        equal(u.opened, 0)
        equal(u.presses, 0)
        check(l.used.isEmpty)
      }
    }
  }
  func testIdentityRevalidationBeforePress() {
    for failureAt in 2...4 {
      let s = MockStore()
      s.invalidateAt = failureAt
      let u = MockUI()
      let l = MockLedger()
      let a = Sender(store: s, ui: u, ledger: l, pause: { _ in })
      throwsCode("ambiguous_ui_target", try a.send(chat: target, text: "synthetic", requestID: "race"))
      equal(s.identityChecks, failureAt)
      equal(u.opened, 1)
      equal(u.prepared, failureAt == 2 ? 0 : 1)
      equal(u.presses, 0)
      equal(l.used.contains("race"), failureAt == 4)
    }
  }
  func testCollisionAppearingDuringSend() throws {
    for failureAt in 2...4 {
      let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
      defer { try? FileManager.default.removeItem(atPath: path) }
      func mutate(_ sql: String) throws {
        var writer: OpaquePointer?
        guard sqlite3_open(path, &writer) == SQLITE_OK else {
          throw WAError("fixture_error", "Cannot open synthetic fixture")
        }
        defer { sqlite3_close(writer) }
        guard sqlite3_exec(writer, sql, nil, nil, nil) == SQLITE_OK else {
          throw WAError("fixture_error", "Cannot update synthetic fixture")
        }
      }
      try mutate("""
        CREATE TABLE ZWACHATSESSION(Z_PK INTEGER,ZCONTACTJID TEXT,ZPARTNERNAME TEXT);
        CREATE TABLE ZWAMESSAGE(Z_PK INTEGER,ZCHATSESSION INTEGER,ZMESSAGEDATE REAL,ZISFROMME INTEGER,ZTEXT TEXT,ZMESSAGETYPE INTEGER,ZGROUPMEMBER INTEGER);
        INSERT INTO ZWACHATSESSION VALUES(1,'synthetic@g.us','Synthetic team');
        """)
      let db = try Store(path: path)
      let c = try db.resolve(.jid("synthetic@g.us"))
      try db.requireUniqueName(c)
      let u = MockUI()
      let l = MockLedger()
      let insertCollision = {
        try mutate("INSERT INTO ZWACHATSESSION VALUES(2,'other@g.us','Synthetic team\u{200F}')")
      }
      switch failureAt {
      case 2: u.onOpen = insertCollision
      case 3: u.onPrepare = insertCollision
      default: l.onReserve = insertCollision
      }
      let a = Sender(store: db, ui: u, ledger: l, pause: { _ in })
      throwsCode("ambiguous_ui_target", try a.send(chat: c, text: "synthetic", requestID: "race"))
      equal(u.opened, 1)
      equal(u.prepared, failureAt == 2 ? 0 : 1)
      equal(u.presses, 0)
      equal(l.used.contains("race"), failureAt == 4)
      // The failure remains even when subsequently resolved by the exact JID.
      throwsCode("ambiguous_ui_target", try db.requireUniqueName(db.resolve(.jid(c.jid))))
    }
  }
  func testSharedRecipientNormalization() {
    let key = RecipientDisplayIdentity.normalized
    equal(key(" Café "), key("\u{2067}Cafe\u{0301}\u{2069}"))
    for mark in [0x200E, 0x200F, 0x2066, 0x2067, 0x2068, 0x2069,
                 0x202A, 0x202B, 0x202C, 0x202D, 0x202E] {
      equal(key("A" + String(UnicodeScalar(mark)!) + "B"), "AB")
    }
    equal(key("\u{200E}  \u{2069}"), "")
    check(key("Cafe") != key("Café"))
    check(key("Example") != key("example"))
    check(key("Example  team") != key("Example team"))
  }
  func testSQLiteScopedIncrementalAndInjection() throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    defer { try? FileManager.default.removeItem(atPath: path) }
    var d: OpaquePointer?
    equal(sqlite3_open(path, &d), SQLITE_OK)
    let sql =
      "CREATE TABLE ZWACHATSESSION(Z_PK INTEGER,ZCONTACTJID TEXT,ZPARTNERNAME TEXT); CREATE TABLE ZWAMESSAGE(Z_PK INTEGER,ZCHATSESSION INTEGER,ZMESSAGEDATE REAL,ZISFROMME INTEGER,ZMESSAGETYPE INTEGER,ZGROUPMEMBER INTEGER,ZTEXT TEXT); INSERT INTO ZWACHATSESSION VALUES(1,'123@g.us','Synthetic group'),(2,'other@g.us','Other'),(3,'duplicate1@g.us','Duplicate'),(4,'duplicate2@g.us','Duplicate'); INSERT INTO ZWAMESSAGE VALUES(1,1,123,0,0,7,'old'),(2,2,124,0,0,8,'secret'),(3,1,125,1,0,NULL,'new');"
    equal(sqlite3_exec(d, sql, nil, nil, nil), SQLITE_OK)
    sqlite3_close(d)
    let db = try Store(path: path)
    let c = try db.resolve(.jid("123@g.us"))
    equal(c, target)
    try db.requireUniqueName(c)
    let u = MockUI()
    let l = MockLedger()
    let a = Sender(store: db, ui: u, ledger: l, pause: { _ in })
    let receipt = try a.send(chat: c, text: "new synthetic", requestID: "unique", maxPolls: 1)
    equal(receipt.status, "indeterminate") // The mock did not insert a message into SQLite.
    equal(u.presses, 1)
    check(l.used.contains("unique"))
    equal(try db.read(c, after: 1).map(\.text), ["new"])
    equal(try db.matchingAfter(c, id: 1, text: "new"), [3])
    throwsError(try db.resolve(.name("Duplicate")))
    throwsError(try db.resolve(.name("' OR 1=1 --")))
    throwsError(try db.read(c, limit: 101))
  }
}

let t = WAUITests()
t.testSuccessAndReplay()
t.testWrongRecipientNeverPresses()
t.testAmbiguousNameAndDuplicatePreventUI()
t.testUncertainNeverRetries()
t.testMultipleMatchesIndeterminate()
try t.testSQLiteScopedIncrementalAndInjection()
try t.testEquivalentDBNamesFailBeforeUI()
t.testIdentityRevalidationBeforePress()
t.testSharedRecipientNormalization()
try t.testCollisionAppearingDuringSend()
print("PASS: 10 scenarios, \(count) assertions")
