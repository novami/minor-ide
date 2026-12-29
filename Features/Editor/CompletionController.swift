import AppKit

/// Completion in one editor pane. A session starts when a word character (not a digit)
/// or a trigger character of the server is typed outside strings and comments, or with ⌃Space /
/// ⌥Esc. It lives while the caret stays in the typed word. The list is filtered locally as the word
/// grows and asked again only when the server marked it incomplete. A result whose text changed in
/// another way is dropped with its session. Return or Tab inserts the item at every caret (snippet
/// with Tab stops, imports and other additional edits in the same undo step), a commit character of
/// the item inserts it and then itself, Esc closes the list. Files without a server may have a
/// local source of proposals, which behaves the same.
@MainActor
final class CompletionController {
	private weak var editor: EditorView?
	private let endpoint: () -> (server: LanguageServer, uri: String)?
	/// Proposals from the app's own index, for files without a server that completes.
	var local: (() -> LocalCompletion?)?
	/// A dot starts the list of the local source (names after `schema.` in SQL).
	var localDotTriggers: (() -> Bool)?

	/// The user's code templates for the file.
	var templates: (() -> [CompletionItem])?

	/// Statements made of the expression before a dot, for the word at an offset up to the caret.
	var postfix: ((Int, Int, Rope) -> [CompletionItem])?

	/// An item went in.
	var onAccepted: (() -> Void)?

	private enum Source {
		case server(LanguageServer, uri: String, CompletionSupport)
		case local(LocalCompletion)

		var encoding: PositionEncoding {
			if case .server(_, _, let support) = self { support.encoding } else { .utf16 }
		}
	}

	private enum Trigger { case invoked, typed, character(UInt8) }

	private struct Session {
		let id: Int
		var trigger: Trigger
		let source: Source
		/// Start of the word being completed. Everything typed since goes in after it.
		let anchor: Int
		/// Follows edits: an edit in front of the word moves it, which ends the session.
		let anchorID: AnchorID
		let line: Int
		/// Text and caret the current list was computed on (its ranges refer to them).
		var resultRope = Rope()
		var resultCaret = 0
		var list = CompletionList(.null)
		/// Counts the lists of the session: a late resolve must not land in a newer list.
		var generation = 0
		var shown: [Int] = []
		var selected = 0
		var inFlight: Task<Void, Never>?
		/// The text changed while an incomplete list was being asked for.
		var askAgain = false
		/// `completionItem/resolve` requests by item index (of the current generation).
		var resolving: [Int: Task<JSONValue?, Never>] = [:]
	}

	private var session: Session?
	private var nextID = 0
	private var popup: CompletionPopup?
	private var observers: [NSObjectProtocol] = []

	init(editor: EditorView, endpoint: @escaping () -> (server: LanguageServer, uri: String)?) {
		self.editor = editor
		self.endpoint = endpoint
	}

	var isShowing: Bool { popup?.isVisible ?? false }

	// MARK: Editor events

	/// Before typed text goes in: a commit character of the selected item accepts it.
	func willType(_ text: String) {
		guard let popup, popup.isVisible, let s = session, !s.shown.isEmpty, text.utf8.count == 1,
		      let c = text.utf8.first, s.list.items[s.shown[s.selected]].commitCharacters.contains(c) else { return }
		accept(s.selected, plain: true)
	}

	/// Text typed in the editor (after it went in).
	func typed(_ text: String) {
		guard session == nil, let editor, text.utf8.count == 1, let c = text.utf8.first,
		      editor.selections.all.allSatisfy(\.isEmpty), !editor.typedInStringOrComment(editor.caret) || editor.isInNamedString(editor.caret),
		      let source = source() else { return }
		if isTrigger(c, for: source) {
			start(.character(c), source)
		} else if Self.isWord(c), let first = wordStart(), !(0x30...0x39).contains(editor.rope.byte(at: first)) {
			start(.typed, source)
		}
	}

	/// After any change of the text: the session goes on while the caret is in its word.
	func textChanged() {
		guard let current = session else { return }
		guard isValid() else { return close() }
		if current.list.isIncomplete { ask() }
		refilter()
	}

	func caretsChanged() {
		if session != nil, !isValid() { close() }
	}

	/// ⌃Space, ⌥Esc (Edit › Show Completions).
	func invoke() {
		close()
		guard let source = source(), let editor, editor.selections.all.allSatisfy(\.isEmpty) else { return NSSound.beep() }
		start(.invoked, source)
	}

	/// Keys while the list shows: arrows, Page Up/Down, Return/Tab, Esc. Also ⌥Esc anytime.
	func handle(_ selector: Selector) -> Bool {
		if selector == #selector(NSResponder.complete(_:)) {
			invoke()
			return true
		}
		guard let popup, popup.isVisible, var s = session, !s.shown.isEmpty else { return false }
		let count = s.shown.count
		switch selector {
		case #selector(NSResponder.moveUp(_:)): s.selected = (s.selected - 1 + count) % count
		case #selector(NSResponder.moveDown(_:)): s.selected = (s.selected + 1) % count
		case #selector(NSResponder.pageUp(_:)), #selector(NSResponder.scrollPageUp(_:)):
			s.selected = max(0, s.selected - CompletionPopup.visibleRows)
		case #selector(NSResponder.pageDown(_:)), #selector(NSResponder.scrollPageDown(_:)):
			s.selected = min(count - 1, s.selected + CompletionPopup.visibleRows)
		case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)):
			accept(s.selected)
			return true
		case #selector(NSResponder.cancelOperation(_:)):
			close()
			return true
		default:
			return false
		}
		session = s
		popup.select(s.selected)
		selectionChanged()
		return true
	}

	func close() {
		if let s = session {
			s.inFlight?.cancel()
			editor?.anchors.remove(s.anchorID)
		}
		session = nil
		popup?.hide()
		for o in observers { NotificationCenter.default.removeObserver(o) }
		observers = []
	}

	// MARK: Session

	private func wordStart() -> Int? {
		guard let editor else { return nil }
		var start = editor.caret
		while start > 0, Self.isWord(editor.rope.byte(at: start - 1)) { start -= 1 }
		return start < editor.caret ? start : nil
	}

	/// The file's server when it completes, else the local source.
	private func source() -> Source? {
		// Names of a database in a string, which the server knows nothing about.
		if let editor, editor.isInNamedString(editor.caret), let local = local?() { return .local(local) }
		if let end = endpoint(), let support = end.server.completionSupport {
			return .server(end.server, uri: end.uri, support)
		}
		if let local = local?() { return .local(local) }
		// Any file offers the templates of its language.
		return templates?().isEmpty == false ? .local { _, _ in CompletionList(.null) } : nil
	}

	private func isTrigger(_ c: UInt8, for source: Source) -> Bool {
		if case .server(_, _, let support) = source { return support.triggerCharacters.contains(c) }
		guard let editor, editor.caret > 0 else { return false }
		if c == UInt8(ascii: "$") { return true }
		if c == UInt8(ascii: "@") { return editor.language?.name == SyntaxLanguage.neon.name }
		if c == UInt8(ascii: "'") || c == UInt8(ascii: "\"") { return editor.isInNamedString(editor.caret) }
		// Classes, pseudo-classes, rules and names with a dash in a style.
		if editor.language?.name == SyntaxLanguage.css.name { return ".:@-".utf8.contains(c) }
		if c == UInt8(ascii: "-"), WebPlace.isInVariable(editor.rope.bytes(in: max(0, editor.caret - 200)..<editor.caret)) { return true }
		if c == UInt8(ascii: ".") { return localDotTriggers?() == true }
		// The next part of `nav-item` or `md:flex`.
		if c == UInt8(ascii: "-") || c == UInt8(ascii: ":") && editor.caret > 1 && editor.rope.byte(at: editor.caret - 2) != c, editor.isInClassName(editor.caret) { return true }
		// Only the last character of `->` and `::`.
		guard editor.caret > 1 else { return false }
		let before = editor.rope.byte(at: editor.caret - 2)
		return c == UInt8(ascii: ">") && before == UInt8(ascii: "-") || c == UInt8(ascii: ":") && before == c
	}

	private func start(_ trigger: Trigger, _ source: Source) {
		guard let editor else { return }
		let caret = editor.caret
		var anchor = caret
		if case .character = trigger {} else { anchor = wordStart() ?? caret }
		nextID += 1
		let anchorID = editor.anchors.add(at: anchor, bias: .before)
		session = Session(id: nextID, trigger: trigger, source: source,
		                  anchor: anchor, anchorID: anchorID, line: editor.rope.line(containing: caret))
		ask()
	}

	private func isValid() -> Bool {
		guard let s = session, let editor, editor.selections.all.allSatisfy(\.isEmpty),
		      editor.anchors.offset(of: s.anchorID) == s.anchor else { return false }
		let caret = editor.caret, rope = editor.rope
		guard caret >= s.anchor, caret - s.anchor <= 256, caret <= rope.byteCount, rope.line(containing: caret) == s.line else { return false }
		return rope.bytes(in: s.anchor..<caret).allSatisfy(Self.isWord)
	}

	/// Asks for the list at the caret. One request at a time.
	private func ask() {
		guard var s = session, let editor else { return }
		if s.inFlight != nil {
			s.askAgain = true
			session = s
			return
		}
		let rope = editor.rope, caret = editor.caret
		let id = s.id, fetch = fetcher(s, rope: rope, caret: caret)
		s.inFlight = Task { [weak self] in
			let list = await fetch()
			guard !Task.isCancelled else { return }
			self?.received(list, id: id, rope: rope, caret: caret)
		}
		session = s
	}

	private func fetcher(_ s: Session, rope: Rope, caret: Int) -> @MainActor () async -> CompletionList? {
		switch s.source {
		case .local(let local):
			return { await local(caret, rope) }
		case .server(let server, let uri, let support):
			var context: JSONValue = ["triggerKind": 1]
			if s.list.isIncomplete {
				context = ["triggerKind": 3] // asking again for an incomplete list
			} else if case .character(let c) = s.trigger {
				context = ["triggerKind": 2, "triggerCharacter": .string(String(UnicodeScalar(c)))]
			}
			let params: JSONValue = [
				"textDocument": ["uri": .string(uri)],
				"position": rope.position(ofByte: caret, encoding: support.encoding).json,
				"context": context,
			]
			return { (try? await server.request("textDocument/completion", params)).map { CompletionList($0) } }
		}
	}

	private func received(_ list: CompletionList?, id: Int, rope: Rope, caret: Int) {
		guard var s = session, s.id == id else { return }
		s.inFlight = nil
		if var list {
			// Templates are code, not names inside of a string.
			let isString = editor?.isInNamedString(s.anchor) == true
			if !isString, offersTemplates(at: s.anchor, in: rope), let templates = templates?() { list.add(templates: templates) }
			if !isString, let found = postfix?(s.anchor, caret, rope), !found.isEmpty { list.add(templates: found) }
			let old = s.shown.isEmpty ? nil : s.list.items[s.shown[s.selected]].label
			s.list = list
			s.generation += 1
			s.resolving = [:]
			s.resultRope = rope
			s.resultCaret = caret
			s.shown = []
			s.selected = 0
			session = s
			refilter(keeping: old)
		} else {
			session = s
		}
		if session?.askAgain == true, session?.list.isIncomplete == true {
			session?.askAgain = false
			ask()
		}
	}

	/// Not after `->`, `::`, `$`, a dot or a backslash, where only a member or a name can follow.
	private func offersTemplates(at anchor: Int, in rope: Rope) -> Bool {
		guard anchor > 0 else { return true }
		let last = rope.byte(at: anchor - 1), before = anchor > 1 ? rope.byte(at: anchor - 2) : 0
		if "$.\\".utf8.contains(last) { return false }
		return !(last == UInt8(ascii: ">") && before == UInt8(ascii: "-") || last == UInt8(ascii: ":") && before == last)
	}

	/// Filters the list by the typed word and shows it (hidden when nothing matches).
	private func refilter(keeping label: String? = nil) {
		guard var s = session, let editor else { return }
		let previous = label ?? (s.shown.isEmpty ? nil : s.list.items[s.shown[s.selected]].label)
		let prefix = editor.rope.string(in: s.anchor..<editor.caret)
		s.shown = s.list.silentWords.contains(prefix.lowercased()) ? [] : s.list.filtered(by: prefix) { range in
			let start = s.resultRope.byteOffset(of: range.start, encoding: s.source.encoding)
			// The text in front of the word has not changed since the result.
			return start < s.anchor && s.anchor - start < 64 ? editor.rope.string(in: start..<s.anchor) : ""
		}
		if let i = s.list.template(named: prefix, in: s.shown) {
			s.selected = i
		} else if let previous, let i = s.shown.firstIndex(where: { s.list.items[$0].label == previous }) {
			s.selected = i
		} else {
			s.selected = prefix.isEmpty ? (s.shown.firstIndex { s.list.items[$0].preselect } ?? 0) : 0
		}
		let changed = s.shown.isEmpty || previous != s.list.items[s.shown[s.selected]].label
		session = s
		guard !s.shown.isEmpty else {
			popup?.hide()
			return
		}
		let wasVisible = isShowing
		show()
		if changed || !wasVisible { selectionChanged() }
	}

	private func show() {
		guard let s = session, let editor, let window = editor.window else { return }
		let popup = self.popup ?? CompletionPopup()
		self.popup = popup
		popup.onSelect = { [weak self] row in
			guard let self, var s = session, row < s.shown.count, row != s.selected else { return }
			s.selected = row
			session = s
			selectionChanged()
		}
		popup.onAccept = { [weak self] row in self?.accept(row) }
		let rows = s.shown.map { CompletionPopup.Row(s.list.items[$0]) }
		popup.show(rows, selected: s.selected, docs: s.list.items[s.shown[s.selected]].documentation,
		           at: anchorRect(), parent: window, font: editor.font)
		if observers.isEmpty {
			let center = NotificationCenter.default
			observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
				MainActor.assumeIsolated { self?.close() }
			})
			// Scrolling moves the list with the word. It hides while the word is out of view.
			if let clip = editor.enclosingScrollView?.contentView {
				clip.postsBoundsChangedNotifications = true
				observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
					MainActor.assumeIsolated { self?.followScroll() }
				})
			}
		}
	}

	/// Screen rect of the word's start.
	private func anchorRect() -> NSRect {
		guard let s = session, let editor else { return .zero }
		let utf16 = editor.rope.utf16Offset(ofByte: s.anchor)
		return editor.firstRect(forCharacterRange: NSRange(location: utf16, length: 0), actualRange: nil)
	}

	private func followScroll() {
		guard let popup, session?.shown.isEmpty == false, let editor, let window = editor.window,
		      let clip = editor.enclosingScrollView?.contentView else { return }
		let rect = anchorRect()
		let visible = window.convertToScreen(clip.convert(clip.bounds, to: nil))
		if visible.contains(NSPoint(x: rect.minX, y: rect.midY)) { popup.move(to: rect) } else { popup.hide() }
	}

	/// The selected item changed: its documentation, a resolve for it and a spoken announcement.
	private func selectionChanged() {
		guard let s = session, !s.shown.isEmpty else { return }
		let index = s.shown[s.selected], item = s.list.items[index]
		popup?.setDocs(item.documentation)
		announce(item, position: s.selected + 1, of: s.shown.count)
		_ = resolve(index)
	}

	/// Starts (once) `completionItem/resolve` for an item. The task delivers the merged item's JSON.
	private func resolve(_ index: Int) -> Task<JSONValue?, Never>? {
		guard var s = session, case .server(let server, _, let support) = s.source, support.resolves,
		      index < s.list.items.count, !s.list.items[index].resolved else {
			return session?.resolving[index]
		}
		if let running = s.resolving[index] { return running }
		let id = s.id, generation = s.generation, raw = s.list.items[index].raw
		let task = Task<JSONValue?, Never> { [weak self] in
			let json = try? await server.request("completionItem/resolve", raw)
			if let json, let self, var s = session, s.id == id, s.generation == generation {
				s.list.items[index].merge(resolved: json)
				s.resolving[index] = nil
				session = s
				if !s.shown.isEmpty, s.shown[s.selected] == index { popup?.setDocs(s.list.items[index].documentation) }
			}
			return json
		}
		s.resolving[index] = task
		session = s
		return task
	}

	/// `plain`: a commit character accepts. The snippet goes in as text, the caret after it.
	private func accept(_ row: Int, plain: Bool = false) {
		guard let s = session, let editor, row < s.shown.count else { return }
		let index = s.shown[row], item = s.list.items[index]
		let rope = editor.rope, now = editor.caret
		let convert = { (r: LSPRange) -> Range<Int> in
			let old = s.resultRope.range(of: r, encoding: s.source.encoding)
			let lower = min(completionOffset(old.lowerBound, oldCaret: s.resultCaret, caret: now, isEnd: false), rope.byteCount)
			let upper = min(completionOffset(old.upperBound, oldCaret: s.resultCaret, caret: now, isEnd: true), rope.byteCount)
			return lower..<max(lower, upper)
		}
		var range = item.range.map(convert) ?? s.anchor..<now
		// The server may have answered for a newer text: what ends a name stays.
		let rest = rope.bytes(in: min(now, range.upperBound)..<range.upperBound)
		if let end = rest.firstIndex(where: { $0 <= 0x20 || "<>=\"'`}".utf8.contains($0) }) { range = range.lowerBound..<now + end }
		// A completion never reaches to another line, whatever the server says.
		let oneLine = rope.line(containing: range.lowerBound) == rope.line(containing: now)
			&& rope.line(containing: range.upperBound) == rope.line(containing: now)
		if !oneLine || (!range.contains(now) && range.upperBound != now) { range = s.anchor..<now }
		// Other carets: the same typed word in front of them is replaced too.
		let prefix = Array(rope.bytes(in: s.anchor..<now))
		var ranges = [range]
		for sel in editor.selections.all where sel.head != now {
			let c = sel.head, start = c - prefix.count
			let typed = start >= 0 && Array(rope.bytes(in: start..<c)) == prefix
			ranges.append(typed ? start..<c : c..<c)
		}
		ranges.sort { $0.lowerBound < $1.lowerBound }
		if zip(ranges, ranges.dropFirst()).contains(where: { $0.upperBound > $1.lowerBound }) { ranges = [range] }
		let extra = item.additionalTextEdits.map { (convert($0.range), $0.newText) }
		// An item still being resolved may bring its imports late: they join the same undo step.
		// Without a server that resolves there is nothing to wait for.
		let pending = item.resolved || !item.additionalTextEdits.isEmpty ? nil : resolve(index)
		let resultRope = s.resultRope, encoding = s.source.encoding, front = ranges[0].lowerBound
		close()
		let snippet = plain ? Snippet(text: item.snippet.text) : item.snippet
		editor.insertSnippet(snippet, replacing: ranges, additionalEdits: extra)
		onAccepted?()
		guard let pending else { return }
		let version = editor.document.version
		Task { [weak editor] in
			guard let json = await pending.value, let editor, editor.document.version == version else { return }
			// Only edits in front of the completed word: that text has not changed since the result.
			let late = (json["additionalTextEdits"]?.arrayValue ?? []).compactMap { TextEdit($0) }
				.map { (resultRope.range(of: $0.range, encoding: encoding), $0.newText) }
				.filter { $0.0.upperBound <= front }
			if !late.isEmpty { editor.replaceJoiningUndo(late) }
		}
	}

	private func announce(_ item: CompletionItem, position: Int, of count: Int) {
		guard NSWorkspace.shared.isVoiceOverEnabled else { return }
		let text = [item.label, item.detail].compactMap { $0 }.joined(separator: ", ") + ", " + Strings.common.indexOfTotal(index: position, total: count)
		NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
		                     userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
	}

	static func isWord(_ b: UInt8) -> Bool {
		(0x30...0x39).contains(b) || (0x41...0x5A).contains(b) || (0x61...0x7A).contains(b) || b == 0x5F || b >= 0x80
	}
}
