import CSQLite
import Darwin
import Foundation
import WAUICore

let fixtureHome = URL(fileURLWithPath: CommandLine.arguments[1])
let fixtureDatabase = fixtureHome.appendingPathComponent("synthetic.sqlite").path
var fixtureArgs: [String] = []
var failures = 0
var assertions = 0
func check(_ value: Bool, _ note: String) {
  assertions += 1
  if !value { failures += 1; print("FAIL: " + note) }
}
func result(_ body: () throws -> Void) -> String {
  do { try body(); return "ok" } catch { return (error as? WAError)?.code ?? "unexpected" }
}
var writer: OpaquePointer?
func sql(_ text: String) throws {
  guard sqlite3_exec(writer, text, nil, nil, nil) == SQLITE_OK else {
    throw WAError("fixture", "synthetic SQL failed")
  }
}

// The production CLI runs against this UI boundary. No OS UI APIs are linked.
final class AXAdapter: SenderUI {
  static let trusted = false
  static let pid: Int? = nil
  static var operations = 0
  static var unprotectedOperations = 0
  var chat: Chat?
  var text: String?
  init(community: String? = nil) throws {}
  func inspect() throws -> [String: Bool] { [:] }
  func diagnostic(_ chat: Chat) throws -> [String: Bool] { [:] }
  func observeLock() {
    Self.operations += 1
    if result({ _ = try Ledger() }) != "busy" { Self.unprotectedOperations += 1 }
  }
  func open(_ chat: Chat) throws { observeLock(); self.chat = chat }
  func probe(_ chat: Chat) throws -> [String: Bool] { observeLock(); return ["sent": false] }
  func prepare(_ chat: Chat, text: String) throws { observeLock(); self.text = text }
  func assertReady(_ chat: Chat, text: String) throws { observeLock() }
  func pressSendOnce() throws {
    observeLock()
    // All values here are fixed synthetic test strings, never live input.
    try sql("INSERT INTO ZWAMESSAGE VALUES(1,1,\(Date().timeIntervalSince1970 - 978307200),1,0,NULL,'synthetic outbound')")
  }
}

func tests() throws {
  try FileManager.default.createDirectory(at: fixtureHome, withIntermediateDirectories: true)
  guard sqlite3_open(fixtureDatabase, &writer) == SQLITE_OK else { throw WAError("fixture", "open") }
  defer { sqlite3_close(writer) }
  try sql("CREATE TABLE ZWACHATSESSION(Z_PK INTEGER,ZCONTACTJID TEXT,ZPARTNERNAME TEXT)")
  try sql("CREATE TABLE ZWAMESSAGE(Z_PK INTEGER,ZCHATSESSION INTEGER,ZMESSAGEDATE REAL,ZISFROMME INTEGER,ZMESSAGETYPE INTEGER,ZGROUPMEMBER INTEGER,ZTEXT TEXT)")
  try sql("INSERT INTO ZWACHATSESSION VALUES(1,'synthetic@g.us','Synthetic team')")
  let target = Chat(id: 1, jid: "synthetic@g.us", name: "Synthetic team")
  let other = Chat(id: 2, jid: "other@g.us", name: "Other synthetic team")

  let changed = DraftAdapter(target)
  changed.beforeTree = { n in if n == 2 { changed.navigate(other) } }
  check(result { try changed.prepare(target, text: "synthetic private text") } == "unverified_recipient", "navigation aborts preparation")
  check(changed.writes.isEmpty, "navigation before composer acquisition must cause ZERO draft writes")
  check(changed.composer.text.isEmpty, "other chat's composer remains empty")
  let normal = DraftAdapter(target)
  check(result { try normal.prepare(target, text: "synthetic private text") } == "ok", "stable target accepts draft")
  check(normal.writes.count == 1 && normal.writes[0].0 == target.id, "stable draft belongs to target")
  let existing = DraftAdapter(target); existing.composer.text = "existing synthetic draft"
  check(result { try existing.prepare(target, text: "replacement") } == "existing_draft_or_unknown", "existing draft refused")
  check(existing.writes.isEmpty, "existing draft untouched")

  let commands = [
    ["open", "--jid", target.jid, "--execute"],
    ["probe", "--jid", target.jid],
    ["send", "--jid", target.jid, "--text", "synthetic outbound", "--execute", "--request-id", "synthetic-request"],
  ]
  do {
    let held = try Ledger()
    withExtendedLifetime(held) {
      for args in commands {
        fixtureArgs = args
        let before = AXAdapter.operations
        check(result { _ = try run() } == "busy", args[0] + " must refuse another UI operation's lock")
        check(AXAdapter.operations == before, args[0] + " must not reach UI while lock is held")
      }
      for args in [["open", "--jid", target.jid], ["send", "--jid", target.jid, "--text", "synthetic dry run"], ["read", "--jid", target.jid]] {
        fixtureArgs = args
        check(result { _ = try run() } == "ok", args[0] + " nonmutating command needs no lock")
      }
    }
  }
  for args in commands {
    fixtureArgs = args
    let before = AXAdapter.operations
    let unprotectedBefore = AXAdapter.unprotectedOperations
    check(result { _ = try run() } == "ok", args[0] + " completes with available lock")
    check(AXAdapter.operations > before, args[0] + " reached mock UI")
    check(AXAdapter.unprotectedOperations == unprotectedBefore, args[0] + " holds lock during UI actions")
    let after = try Ledger() // Must be released when command returns.
    if args[0] != "send" {
      let files = try FileManager.default.contentsOfDirectory(atPath: after.dir.path)
      check(files == [".lock"], args[0] + " does not reserve a send request")
    } else {
      check(result { try after.checkUnused("synthetic-request") } == "request_already_attempted", "send reserves its request")
    }
  }
}
do { try tests() } catch { failures += 1; print("FAIL: fixture or test error: \(error)") }
print("WAUI regressions: \(assertions) assertions, \(failures) failures; synthetic database and mocked UI only")
exit(failures == 0 ? 0 : 1)
