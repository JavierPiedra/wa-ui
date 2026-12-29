import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import WAUICore

final class AXAdapter: SenderUI {
  static let bundle = "net.whatsapp.WhatsApp"
  static var pid: pid_t? {
    let p = NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
    return p.count == 1 ? p[0].processIdentifier : nil
  }
  static var trusted: Bool { AXIsProcessTrusted() }
  let app: AXUIElement
  let targetPID: pid_t
  let community: String?
  let startingForeground: pid_t?
  var expected: Chat?
  var draft: String?
  init(community: String? = nil) throws {
    self.community = community
    guard Self.trusted else {
      throw WAError(
        "accessibility_denied",
        "Enable Accessibility for the process running this CLI; no permission is requested implicitly."
      )
    }
    guard let pid = Self.pid else {
      throw WAError(
        "app_not_running", "Open the official WhatsApp app first; exactly one instance is required."
      )
    }
    targetPID = pid
    app = AXUIElementCreateApplication(pid)
    startingForeground = NSWorkspace.shared.frontmostApplication?.processIdentifier
    AXUIElementSetMessagingTimeout(app, 1.0)
  }
  func attr(_ e: AXUIElement, _ key: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, key as CFString, &v) == .success ? v : nil
  }
  func string(_ e: AXUIElement, _ key: String) -> String? { attr(e, key) as? String }
  func id(_ e: AXUIElement) -> String? { string(e, kAXIdentifierAttribute) }
  func actions(_ e: AXUIElement) -> [String] {
    var a: CFArray?
    guard AXUIElementCopyActionNames(e, &a) == .success else { return [] }
    return a as? [String] ?? []
  }
  func valueObservation(_ e: AXUIElement) -> (AXError, String?) {
    var v: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(e, kAXValueAttribute as CFString, &v)
    return (error, v as? String)
  }
  func emptyComposer(_ e: AXUIElement, nodes: [AXUIElement]) -> Bool {
    let (r, v) = valueObservation(e)
    if r == .success && v == "" { return true }
    if r == .noValue && v == nil && canSet(e)
      && !nodes.contains(where: { id($0) == "ChatBar_SendButton" })
    {
      return true
    }
    return false
  }
  func canSet(_ e: AXUIElement) -> Bool {
    var b = DarwinBoolean(false)
    return AXUIElementIsAttributeSettable(e, kAXValueAttribute as CFString, &b) == .success
      && b.boolValue
  }
  func set(_ e: AXUIElement, _ value: String) throws {
    guard canSet(e) else {
      throw WAError(
        "ax_value_not_settable",
        "WhatsApp does not expose a settable accessibility value. No keyboard or mouse fallback.")
    }
    guard
      AXUIElementSetAttributeValue(e, kAXValueAttribute as CFString, value as CFString) == .success
    else {
      throw WAError(
        "ax_write_failed", "Could not set accessibility value; inspect the draft before retrying.")
    }
  }
  func press(_ e: AXUIElement) throws {
    guard actions(e).contains(kAXPressAction as String) else {
      throw WAError(
        "ax_action_unavailable", "Target has no semantic AXPress action. No coordinate fallback.")
    }
    guard AXUIElementPerformAction(e, kAXPressAction as CFString) == .success else {
      throw WAError("ax_action_failed", "AXPress was not confirmed.")
    }
  }
  func all(_ root: AXUIElement) -> [AXUIElement] {
    var queue: [(AXUIElement, Int)] = [(root, 0)]
    var offset = 0
    var seen = Set<CFHashCode>()
    var out: [AXUIElement] = []
    while offset < queue.count && out.count < 2500 {
      let (e, d) = queue[offset]
      offset += 1
      if !seen.insert(CFHash(e)).inserted { continue }
      out.append(e)
      if d < 18 {
        let cs = attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
        queue.append(contentsOf: cs.map { ($0, d + 1) })
      }
    }
    return out
  }
  func window() throws -> AXUIElement {
    let wins = attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    guard wins.count == 1 else {
      throw WAError(
        "ambiguous_window", "Exactly one WhatsApp window is required, found \(wins.count).")
    }
    return wins[0]
  }
  func unique(_ identifier: String, in nodes: [AXUIElement]) throws -> AXUIElement {
    let x = nodes.filter { id($0) == identifier }
    guard x.count == 1 else {
      throw WAError(
        "ax_element_missing_or_ambiguous", "Expected one \(identifier), found \(x.count).")
    }
    return x[0]
  }
  func clean(_ s: String) -> String {
    RecipientDisplayIdentity.normalized(s)
  }
  func label(_ n: AXUIElement) -> String? {
    for key in [kAXDescriptionAttribute, kAXTitleAttribute] {
      if let s = string(n, key), !s.isEmpty { return clean(s) }
    }
    return nil
  }
  func header(_ nodes: [AXUIElement]) throws -> String {
    let h = try unique("NavigationBar_HeaderViewButton", in: nodes)
    guard let l = label(h) else {
      throw WAError("unverified_recipient", "Active recipient label absent.")
    }
    return l
  }
  func guardFocus() throws {
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == startingForeground else {
      throw WAError("focus_changed", "Foreground changed during operation; stop and inspect.")
    }
  }
  func tree() throws -> [AXUIElement] {
    try guardFocus()
    return try all(window())
  }
  func wait(_ seconds: Double, _ predicate: () throws -> Bool) throws {
    let end = Date().addingTimeInterval(seconds)
    repeat {
      try guardFocus()
      if try predicate() { return }
      Thread.sleep(forTimeInterval: 0.10)
    } while Date() < end
    throw WAError("ax_timeout", "Expected accessibility state did not appear; no automatic retry.")
  }
  func active(_ c: Chat) throws -> Bool {
    let nodes = try tree()
    return (try? header(nodes)) == clean(c.name)
  }
  func namedRows(_ c: Chat, nodes: [AXUIElement]) -> [AXUIElement] {
    // Restrict target candidates to known chat/search list containers; never message bubbles.
    let lists = nodes.filter {
      let identifier = id($0) ?? ""
      return [
        "ChatListView_TableView", "ParentGroupNavigationViewController_TableView",
        "ChatListSearchView_TableView",
      ].contains(identifier) || clean(string($0, kAXDescriptionAttribute) ?? "") == "Search results"
    }
    var seen = Set<CFHashCode>()
    return lists.flatMap { all($0) }.filter { n in
      guard seen.insert(CFHash(n)).inserted, label(n) == clean(c.name) else { return false }
      let role = string(n, kAXRoleAttribute) ?? ""
      return ["AXButton", "AXRow", "AXStaticText", "AXCell", "AXGroup"].contains(role)
    }
  }
  func candidates(_ c: Chat, nodes: [AXUIElement]) -> [AXUIElement] {
    namedRows(c, nodes: nodes).filter { actions($0).contains(kAXPressAction as String) }
  }
  func diagnostic(_ chat: Chat) throws -> [String: Any] {
    let n = try tree()
    let rows = namedRows(chat, nodes: n)
    let search = n.filter { id($0) == "TokenizedSearchBar_TextView" }
    return [
      "activeMatches": (try? header(n)) == clean(chat.name),
      "namedRows": rows.map {
        ["role": string($0, kAXRoleAttribute) ?? "?", "actions": actions($0)]
      },
      "search": search.map {
        [
          "role": string($0, kAXRoleAttribute) ?? "?", "actions": actions($0),
          "focused": focused($0), "settable": canSet($0),
        ]
      },
      "focusedIdentifier":
        (attr(app, kAXFocusedUIElementAttribute).flatMap { v in
          CFGetTypeID(v) == AXUIElementGetTypeID() ? id(v as! AXUIElement) : nil
        }) ?? "none",
    ]
  }
  func open(_ chat: Chat) throws {
    expected = chat
    if try active(chat) { return }
    var nodes = try tree()
    var matches = candidates(chat, nodes: nodes)
    if matches.isEmpty && !nodes.contains(where: { id($0) == "TokenizedSearchBar_TextView" }) {
      // The community submenu may hide the global search field; back out semantically once.
      let back = try unique("BackButton", in: nodes)
      try press(back)
      try wait(2) {
        let n = try self.tree()
        return n.contains { self.id($0) == "TokenizedSearchBar_TextView" }
          || !self.candidates(chat, nodes: n).isEmpty
      }
      nodes = try tree()
      matches = candidates(chat, nodes: nodes)
    }
    if matches.isEmpty, let community {
      let prefix = clean(community) + " community"
      let list = try unique("ChatListView_TableView", in: nodes)
      let rows = all(list).filter { e in
        guard let l = label(e) else { return false }
        return (l == prefix || l.hasPrefix(prefix + ".") || l.hasPrefix(prefix + ","))
          && actions(e).contains(kAXPressAction as String)
      }
      guard rows.count == 1 else {
        throw WAError("community_not_unique", "Expected one accessible, exact community row.")
      }
      try press(rows[0])
      try wait(3) {
        let n = try self.tree()
        guard let h = try? self.unique("ParentGroupNavigation_HeaderButton", in: n),
          self.label(h) == self.clean(community)
        else { return false }
        return !self.candidates(chat, nodes: n).isEmpty
      }
      nodes = try tree()
      matches = candidates(chat, nodes: nodes)
    }
    if matches.isEmpty {
      var field = try unique("TokenizedSearchBar_TextView", in: nodes)
      if !canSet(field) && actions(field).contains(kAXPressAction as String) {
        try press(field)
        try wait(1.5) {
          let n = try self.tree()
          guard let f = try? self.unique("TokenizedSearchBar_TextView", in: n) else { return false }
          return self.canSet(f) || self.focused(f)
        }
      }
      nodes = try tree()
      field = try unique("TokenizedSearchBar_TextView", in: nodes)
      let prior = valueObservation(field)
      guard prior.1 == nil || prior.1 == "" || prior.1 == "Search" else {
        throw WAError("existing_search", "Refusing to overwrite existing search text.")
      }
      if canSet(field) {
        try set(field, chat.name)
      } else {
        try targetedType(field, text: chat.name)
      }
      try wait(3) {
        let n = try self.tree()
        return !self.candidates(chat, nodes: n).isEmpty
      }
      nodes = try tree()
      matches = candidates(chat, nodes: nodes)
    }
    guard matches.count == 1 else {
      throw WAError(
        "ambiguous_ui_target", "Accessible search did not return exactly one exact result.")
    }
    try press(matches[0])
    try wait(3) { try self.active(chat) }
  }
  func focused(_ field: AXUIElement) -> Bool {
    guard let f = attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID()
    else { return false }
    return CFEqual(f, field)
  }
  func targetedType(_ field: AXUIElement, text: String) throws {
    guard CGPreflightPostEventAccess() else {
      throw WAError(
        "event_permission_denied",
        "Semantic value did not activate Send; targeted event permission is unavailable.")
    }
    guard !text.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
      throw WAError(
        "multiline_fallback_unavailable",
        "Targeted typing currently supports single-line text only; no Return event will be synthesized."
      )
    }
    if !focused(field) {
      guard
        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
          == .success
      else { throw WAError("focus_unavailable", "Composer cannot be focused semantically.") }
    }
    try guardFocus()
    guard focused(field) else {
      throw WAError(
        "focus_unverified", "Won't target keyboard input without verified composer focus.")
    }
    // Send only Unicode character events to the pinned WhatsApp PID, never global input.
    let source = CGEventSource(stateID: .combinedSessionState)
    for character in text {
      try guardFocus()
      guard focused(field) else {
        throw WAError("focus_changed", "Composer focus changed during targeted typing.")
      }
      let units = Array(String(character).utf16)
      guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
        let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false)
      else { throw WAError("event_unavailable", "Could not construct targeted input event.") }
      units.withUnsafeBufferPointer { p in
        down.keyboardSetUnicodeString(stringLength: p.count, unicodeString: p.baseAddress!)
        up.keyboardSetUnicodeString(stringLength: p.count, unicodeString: p.baseAddress!)
      }
      down.postToPid(targetPID)
      up.postToPid(targetPID)
    }
  }
  func targetedKey(_ code: CGKeyCode, flags: CGEventFlags = []) throws {
    try guardFocus()
    guard
      let down = CGEvent(
        keyboardEventSource: CGEventSource(stateID: .combinedSessionState), virtualKey: code,
        keyDown: true),
      let up = CGEvent(
        keyboardEventSource: CGEventSource(stateID: .combinedSessionState), virtualKey: code,
        keyDown: false)
    else { throw WAError("event_unavailable", "Cannot construct targeted edit event.") }
    down.flags = flags
    up.flags = flags
    down.postToPid(targetPID)
    up.postToPid(targetPID)
  }
  func clearExactDraft(_ chat: Chat, marker: String) throws {
    let nodes = try tree()
    let field = try unique("ChatBar_ComposerTextView", in: nodes)
    guard try header(nodes) == clean(chat.name), string(field, kAXValueAttribute) == marker,
      focused(field), CGPreflightPostEventAccess()
    else {
      throw WAError(
        "cleanup_unverified", "Only a verified exact focused probe draft can be removed.")
    }
    try targetedKey(0, flags: .maskCommand)  // Command-A within the verified composer, never global.
    try wait(0.8) {
      let n = try self.tree()
      let f = try self.unique("ChatBar_ComposerTextView", in: n)
      return (try self.header(n)) == self.clean(chat.name) && self.focused(f)
        && self.string(f, kAXSelectedTextAttribute) == marker
    }
    try targetedKey(51)  // Backspace only after verifying the selection.
    try wait(1.5) {
      let n = try self.tree()
      let f = try self.unique("ChatBar_ComposerTextView", in: n)
      return (try self.header(n)) == self.clean(chat.name) && self.emptyComposer(f, nodes: n)
    }
  }
  func prepare(_ chat: Chat, text: String) throws {
    guard try active(chat) else {
      throw WAError("unverified_recipient", "Active name did not match resolved target.")
    }
    let nodes = try tree()
    guard try header(nodes) == clean(chat.name) else {
      throw WAError("unverified_recipient", "Chat changed before acquiring the composer.")
    }
    let c = try unique("ChatBar_ComposerTextView", in: nodes)
    guard emptyComposer(c, nodes: nodes) else {
      throw WAError(
        "existing_draft_or_unknown", "Composer is not demonstrably empty; refusing to overwrite.")
    }
    draft = text
    func ready() throws -> Bool {
      let n = try self.tree()
      guard (try? self.header(n)) == self.clean(chat.name),
        let composer = try? self.unique("ChatBar_ComposerTextView", in: n)
      else { return false }
      return self.string(composer, kAXValueAttribute) == text
        && n.contains { self.id($0) == "ChatBar_SendButton" }
    }
    try set(c, text)
    do {
      try wait(0.6, ready)
      return
    } catch let error as WAError { guard error.code == "ax_timeout" else { throw error } }
    // Only fall back if we can establish an empty composer, after undoing our exact own draft.
    let next = try tree()
    guard try header(next) == clean(chat.name) else {
      throw WAError("unverified_recipient", "Chat changed while preparing.")
    }
    let field = try unique("ChatBar_ComposerTextView", in: next)
    if string(field, kAXValueAttribute) == text { try set(field, "") }
    let cleared = try tree()
    let f = try unique("ChatBar_ComposerTextView", in: cleared)
    guard try header(cleared) == clean(chat.name), emptyComposer(f, nodes: cleared) else {
      throw WAError(
        "unverified_draft", "Cannot prove composer empty after AX attempt; no targeted typing.")
    }
    try targetedType(f, text: text)
    try wait(2, ready)
  }
  func assertReady(_ chat: Chat, text: String) throws {
    let nodes = try tree()
    guard try header(nodes) == clean(chat.name) else {
      throw WAError("unverified_recipient", "Chat changed before dispatch.")
    }
    let c = try unique("ChatBar_ComposerTextView", in: nodes)
    guard string(c, kAXValueAttribute) == text else {
      throw WAError("unverified_draft", "Composer content differs; refusing send.")
    }
    let send = try unique("ChatBar_SendButton", in: nodes)
    guard actions(send).contains(kAXPressAction as String) else {
      throw WAError("ax_action_unavailable", "No semantic Send action; leave draft for review.")
    }
  }
  func pressSendOnce() throws {
    guard let chat = expected, let draft else {
      throw WAError("unverified_draft", "No prepared message.")
    }
    try assertReady(chat, text: draft)
    let n = try tree()
    guard try header(n) == clean(chat.name),
      string(try unique("ChatBar_ComposerTextView", in: n), kAXValueAttribute) == draft
    else {
      throw WAError(
        "unverified_recipient", "Recipient or draft changed immediately before dispatch.")
    }
    try press(try unique("ChatBar_SendButton", in: n))
  }
  // A reversible, non-sending capability probe; requires an already active exact chat.
  func probe(_ chat: Chat) throws -> [String: Any] {
    guard try active(chat) else {
      throw WAError(
        "unverified_recipient", "Open the intended chat before probing; no navigation performed.")
    }
    let initial = try tree()
    let composer = try unique("ChatBar_ComposerTextView", in: initial)
    guard emptyComposer(composer, nodes: initial) else {
      throw WAError("existing_draft_or_unknown", "Composer must be demonstrably empty.")
    }
    let marker = "[wa-ui local probe — DO NOT SEND] " + UUID().uuidString
    var readiness = false
    var cleanup = false
    var errorCode: String? = nil
    do {
      try prepare(chat, text: marker)
      try assertReady(chat, text: marker)
      readiness = true
    } catch { errorCode = (error as? WAError)?.code ?? "probe_failed" }
    // Restore only our exact synthetic draft in the original target; never overwrite other text.
    if let nodes = try? tree(), (try? header(nodes)) == clean(chat.name),
      let field = try? unique("ChatBar_ComposerTextView", in: nodes)
    {
      if string(field, kAXValueAttribute) == marker {
        do {
          try clearExactDraft(chat, marker: marker)
          cleanup = true
        } catch { cleanup = false }
      } else if emptyComposer(field, nodes: nodes) {
        cleanup = true
      }
    }
    return [
      "status": readiness && cleanup ? "probe_passed" : "probe_incomplete",
      "semanticSendAvailable": readiness, "draftRestored": cleanup, "sent": false,
      "error": errorCode as Any? ?? NSNull(),
    ]
  }
  func inspect() throws -> [String: Any] {
    let n = try tree()
    let c = n.filter { id($0) == "ChatBar_ComposerTextView" }
    let s = n.filter { id($0) == "TokenizedSearchBar_TextView" }
    return [
      "windows": 1, "headerFound": n.contains { id($0) == "NavigationBar_HeaderViewButton" },
      "composerCount": c.count, "composerSettable": c.count == 1 && canSet(c[0]),
      "composerValueStatus": c.count == 1 ? valueObservation(c[0]).0.rawValue : -1,
      "composerHasText": c.count == 1 && !(valueObservation(c[0]).1 ?? "").isEmpty,
      "sendButtonPresent": n.contains { id($0) == "ChatBar_SendButton" },
      "searchSettable": s.count == 1 && canSet(s[0]),
      "searchPressable": s.count == 1 && actions(s[0]).contains(kAXPressAction as String),
      "foregroundIsWhatsApp": startingForeground == targetPID,
      "targetedEventPermission": CGPreflightPostEventAccess(),
      "composerFocused": c.count == 1 && focused(c[0]),
    ]
  }
}
