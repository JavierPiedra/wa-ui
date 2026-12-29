import Foundation

public protocol SenderUI {
  func open(_ chat: Chat) throws
  func prepare(_ chat: Chat, text: String) throws
  func assertReady(_ chat: Chat, text: String) throws
  func pressSendOnce() throws
}
public protocol SendStore {
  func requireUniqueName(_ chat: Chat) throws
  func baseline(_ chat: Chat) throws -> Int64
  func recentDuplicate(_ chat: Chat, text: String, since: Date) throws -> Bool
  func matchingAfter(_ chat: Chat, id: Int64, text: String) throws -> [Int64]
}
extension Store: SendStore {}
public protocol AttemptLedger {
  func checkUnused(_ id: String) throws
  func reserve(_ id: String) throws
}
public struct Sender {
  let store: SendStore
  let ui: SenderUI
  let ledger: AttemptLedger
  let pause: (TimeInterval) -> Void
  public init(
    store: SendStore, ui: SenderUI, ledger: AttemptLedger,
    pause: @escaping (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
  ) {
    self.store = store
    self.ui = ui
    self.ledger = ledger
    self.pause = pause
  }
  public func send(chat: Chat, text: String, requestID: String, maxPolls: Int = 20) throws
    -> SendReceipt
  {
    guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 65_536
    else { throw WAError("invalid_message", "Text must be nonempty and at most 64 KB.") }
    guard !requestID.isEmpty, requestID.utf8.count <= 128 else {
      throw WAError("invalid_request_id", "Supply a unique request ID (1-128 bytes).")
    }
    try ledger.checkUnused(requestID)
    try store.requireUniqueName(chat)
    guard try !store.recentDuplicate(chat, text: text, since: Date().addingTimeInterval(-120))
    else {
      throw WAError(
        "duplicate_recent",
        "An identical outgoing message already exists in the last two minutes; not sending.")
    }
    try ui.open(chat)
    try store.requireUniqueName(chat)
    try ui.prepare(chat, text: text)
    try ui.assertReady(chat, text: text)
    let before = try store.baseline(chat)
    try store.requireUniqueName(chat)
    try ledger.reserve(requestID)
    // The name namespace may change while preparing or reserving the attempt.
    // Revalidate after the reservation and before the adapter's final UI check.
    // A failure here leaves the request reserved, but never invokes Send.
    try store.requireUniqueName(chat)
    // Once reserved, never retry the UI action automatically, even on ambiguous AX errors.
    var dispatchError: String?
    do { try ui.pressSendOnce() } catch {
      dispatchError = "AX reported an error during dispatch; never automatically retry."
    }
    for _ in 0..<max(1, maxPolls) {
      do {
        let ids = try store.matchingAfter(chat, id: before, text: text)
        if ids.count == 1 {
          return SendReceipt(
            status: "recorded_locally", requestID: requestID, messageID: ids[0],
            detail: "Local database evidence, not proof of server delivery.")
        }
        if ids.count > 1 {
          return SendReceipt(
            status: "indeterminate", requestID: requestID,
            detail: "Multiple identical local records; do not retry.")
        }
      } catch {
        return SendReceipt(
          status: "indeterminate", requestID: requestID,
          detail: "Database verification unavailable after attempted dispatch; do not retry.")
      }
      pause(0.25)
    }
    return SendReceipt(
      status: "indeterminate", requestID: requestID,
      detail: dispatchError ?? "No matching local record before timeout; do not retry.")
  }
}
