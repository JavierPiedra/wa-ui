import CryptoKit
import Darwin
import Foundation
import WAUICore

func output<T: Encodable>(_ x: T) throws {
  let e = JSONEncoder()
  e.dateEncodingStrategy = .iso8601
  e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
  FileHandle.standardOutput.write(try e.encode(x))
  FileHandle.standardOutput.write(Data([10]))
}
func json(_ x: [String: Any]) {
  if let d = try? JSONSerialization.data(
    withJSONObject: x, options: [.sortedKeys, .withoutEscapingSlashes])
  {
    FileHandle.standardOutput.write(d)
    FileHandle.standardOutput.write(Data([10]))
  }
}
struct Args {
  let command: String
  var options: [String: String] = [:]
  var flags: Set<String> = []
  init(_ a: [String]) throws {
    guard let c = a.first else {
      throw WAError("usage", "Use doctor, resolve, read, or send --help.")
    }
    command = c
    var i = 1
    let known: Set<String> = [
      "--chat", "--jid", "--after", "--limit", "--text-file", "--text", "--request-id", "--db",
      "--community",
    ]
    let bool: Set<String> = ["--execute", "--help"]
    while i < a.count {
      let k = a[i]
      if bool.contains(k) {
        guard flags.insert(k).inserted else { throw WAError("usage", "Duplicate flag.") }
        i += 1
      } else {
        guard known.contains(k), i + 1 < a.count, options[k] == nil else {
          throw WAError("usage", "Unknown, duplicate, or incomplete option.")
        }
        options[k] = a[i + 1]
        i += 2
      }
    }
  }
  func selector() throws -> WAUICore.Selector {
    switch (options["--chat"], options["--jid"]) {
    case (let n?, nil): return .name(n)
    case (nil, let j?): return .jid(j)
    default: throw WAError("usage", "Provide exactly one --chat or --jid.")
    }
  }
  func number(_ name: String, default def: Int? = nil) throws -> Int? {
    guard let s = options[name] else { return def }
    guard let i = Int(s) else { throw WAError("usage", "Invalid integer option.") }
    return i
  }
}
// Owns the shared UI-operation lock. Only send calls reserve a request ID.
final class Ledger: AttemptLedger {
  let dir: URL
  let fd: Int32
  init() throws {
    dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      ".local/state/wa-ui/requests", isDirectory: true)
    try FileManager.default.createDirectory(
      at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let p = dir.appendingPathComponent(".lock").path
    fd = Darwin.open(p, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw WAError("ledger_unavailable", "Cannot open request lock.") }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      close(fd)
      throw WAError("busy", "Another UI operation is running; no UI action performed.")
    }
  }
  deinit {
    flock(fd, LOCK_UN)
    close(fd)
  }
  func file(_ key: String) -> URL {
    dir.appendingPathComponent(
      SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined())
  }
  func checkUnused(_ id: String) throws {
    if FileManager.default.fileExists(atPath: file(id).path) {
      throw WAError(
        "request_already_attempted",
        "Request ID was reserved earlier. Verify locally; do not resend.")
    }
  }
  func reserve(_ id: String) throws {
    let p = file(id).path
    let n = Darwin.open(p, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
    guard n >= 0 else {
      throw WAError("request_already_attempted", "Could not reserve request ID; not dispatching.")
    }
    defer { close(n) }
    let b = Data("attempted\n".utf8)
    let res = b.withUnsafeBytes { Darwin.write(n, $0.baseAddress, $0.count) }
    guard res == b.count, fsync(n) == 0 else {
      throw WAError("ledger_unavailable", "Could not persist attempt reservation; no dispatch.")
    }
  }
}
func help() {
  print(
    "wa-ui — local agent interface\n  doctor [--db PATH]\n  resolve (--chat NAME | --jid JID)\n  open (--chat NAME | --jid JID) [--community NAME] [--execute]\n  probe (--chat NAME | --jid JID) [already-active empty chat; temporary unsent draft]\n  read (--chat NAME | --jid JID) [--after ROWID] [--limit 1..100]\n  send (--chat NAME | --jid JID) (--text TEXT | --text-file PATH | --text-file -) [--execute --request-id ID]\nDefault send is a dry-run; output JSON except help. No screenshots, pointer events, network client or database mutation."
  )
}
func run() throws -> Int32 {
  let args = try Args(Array(CommandLine.arguments.dropFirst()))
  if args.command == "--help" || args.command == "help" || args.flags.contains("--help") {
    help()
    return 0
  }
  let path = args.options["--db"] ?? Store.defaultPath
  if args.command == "doctor" {
    var result: [String: Any] = [
      "accessibilityTrusted": AXAdapter.trusted, "whatsappRunning": AXAdapter.pid != nil,
      "databaseReadable": false, "uiInspected": false,
    ]
    do {
      _ = try Store(path: path)
      result["databaseReadable"] = true
    } catch { result["databaseError"] = "database_unavailable" }
    if AXAdapter.trusted && AXAdapter.pid != nil {
      do {
        result["ui"] = try AXAdapter().inspect()
        result["uiInspected"] = true
      } catch { result["uiError"] = (error as? WAError)?.code ?? "ax_error" }
    }
    json(result)
    return 0
  }
  let db = try Store(path: path)
  let chat = try db.resolve(args.selector())
  switch args.command {
  case "open":
    try db.requireUniqueName(chat)
    guard args.flags.contains("--execute") else {
      json(["status": "dry_run", "target": chat.name, "uiChanged": false])
      return 0
    }
    guard args.options["--db"] == nil else {
      throw WAError(
        "unsafe_test_database", "Live UI operations do not accept an alternate database.")
    }
    let operation = try Ledger()
    try withExtendedLifetime(operation) {
      try AXAdapter(community: args.options["--community"]).open(chat)
    }
    json(["status": "opened", "target": chat.name, "sent": false])
  case "diagnose-target":
    try db.requireUniqueName(chat)
    json(try AXAdapter().diagnostic(chat))
  case "probe":
    guard args.options["--db"] == nil else {
      throw WAError("unsafe_test_database", "A live UI probe requires the real local database.")
    }
    try db.requireUniqueName(chat)
    let operation = try Ledger()
    try withExtendedLifetime(operation) {
      json(try AXAdapter().probe(chat))
    }
  case "resolve": try output(chat)
  case "read":
    let after = try args.number("--after").map { Int64($0) }
    let limit = try args.number("--limit", default: 20)!
    try output(db.read(chat, after: after, limit: limit))
  case "send":
    let raw: String
    switch (args.options["--text"], args.options["--text-file"]) {
    case (let t?, nil): raw = t
    case (nil, let f?):
      let bytes =
        f == "-"
        ? FileHandle.standardInput.readDataToEndOfFile()
        : try Data(contentsOf: URL(fileURLWithPath: f))
      guard let t = String(data: bytes, encoding: .utf8) else {
        throw WAError("invalid_message", "Text must be UTF-8.")
      }
      raw = t
    default: throw WAError("usage", "Provide exactly one --text or --text-file.")
    }
    guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, raw.utf8.count <= 65_536
    else { throw WAError("invalid_message", "Text must be nonempty and at most 64 KB.") }
    try db.requireUniqueName(chat)
    if !args.flags.contains("--execute") {
      json([
        "status": "dry_run", "target": chat.name, "jid": chat.jid, "textBytes": raw.utf8.count,
        "uiChanged": false,
      ])
      return 0
    }
    guard let req = args.options["--request-id"] else {
      throw WAError("usage", "--execute requires --request-id.")
    }
    guard args.options["--db"] == nil else {
      throw WAError("unsafe_test_database", "Live send does not accept an alternate database.")
    }
    let ledger = try Ledger()
    return try withExtendedLifetime(ledger) {
      let sender = Sender(
        store: db, ui: try AXAdapter(community: args.options["--community"]), ledger: ledger)
      let receipt = try sender.send(chat: chat, text: raw, requestID: req)
      try output(receipt)
      return receipt.status == "recorded_locally" ? 0 : 3
    }
  default: throw WAError("usage", "Unknown command.")
  }
  return 0
}
do { exit(try run()) } catch {
  let e = error as? WAError
  json([
    "status": "error", "error": e?.code ?? "unexpected_error",
    "detail": e?.description ?? "Unexpected failure; no automatic retry.",
  ])
  exit(2)
}
