import Foundation
import WAUICore

let kAXValueAttribute = "value"
final class Composer {
  let owner: Int64
  var text = ""
  init(owner: Int64) { self.owner = owner }
}
struct DraftTree {
  let name: String
  let composer: Composer
  func contains(where predicate: (String) -> Bool) -> Bool {
    !composer.text.isEmpty && predicate("ChatBar_SendButton")
  }
}
final class DraftAdapter {
  var current: Chat
  var composer: Composer
  var draft: String?
  var observations = 0
  var beforeTree: ((Int) -> Void)?
  var writes: [(Int64, String)] = []
  init(_ chat: Chat) { current = chat; composer = Composer(owner: chat.id) }
  func navigate(_ chat: Chat) { current = chat; composer = Composer(owner: chat.id) }
  func clean(_ value: String) -> String { RecipientDisplayIdentity.normalized(value) }
  func tree() throws -> DraftTree {
    observations += 1; beforeTree?(observations)
    return DraftTree(name: current.name, composer: composer)
  }
  func header(_ tree: DraftTree) throws -> String { clean(tree.name) }
  func active(_ chat: Chat) throws -> Bool { try header(tree()) == clean(chat.name) }
  func unique(_ identifier: String, in tree: DraftTree) throws -> Composer { tree.composer }
  func emptyComposer(_ value: Composer, nodes: DraftTree) -> Bool { value.text.isEmpty }
  func string(_ value: Composer, _ key: String) -> String? { value.text }
  func id(_ value: String) -> String { value }
  func set(_ value: Composer, _ text: String) throws {
    writes.append((value.owner, text)); value.text = text
  }
  func wait(_ seconds: Double, _ predicate: () throws -> Bool) throws {
    guard try predicate() else { throw WAError("ax_timeout", "mock state mismatch") }
  }
  func targetedType(_ value: Composer, text: String) throws {
    throw WAError("unexpected_fallback", "No live keyboard API exists in this test")
  }
  // Production prepare() is inserted below unchanged by run.py.
