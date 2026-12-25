import AppKit

/// Documentation of the symbol under the mouse: after the mouse rests on a word for
/// half a second, the server's hover shows below it. It stays while the mouse is on the word or in
/// the popup (to scroll it or click a link) and closes on typing, a click, scrolling and Esc.
/// Edit › Show Documentation (F1) shows it for the symbol at the caret.
@MainActor
final class HoverController {
	private weak var editor: EditorView?
	private let endpoint: () -> (server: LanguageServer, uri: String)?
	/// Documentation from the app's own index, for files without a server that has it.
	var local: (() -> LocalHover?)?
	private var popup: InfoPopup?
	private var askTask: Task<Void, Never>?
	private var hideTask: Task<Void, Never>?
	/// The word whose documentation shows. From the keyboard it does not follow the mouse.
	private var shown: (range: Range<Int>, byMouse: Bool)?
	private var observers: [NSObjectProtocol] = []
	private var generation = 0
	/// Problems in the popup (their related places are links into this list).
	private var shownProblems: [EditorDiagnostic] = []

	static let delay = Duration.milliseconds(500)

	init(editor: EditorView, endpoint: @escaping () -> (server: LanguageServer, uri: String)?) {
		self.editor = editor
		self.endpoint = endpoint
		editor.onMouseWord = { [weak self] in self?.mouseWord($0) }
	}

	var isShowing: Bool { popup?.isVisible ?? false }
	var isAvailable: Bool { editor.map { source(at: $0.caret) != nil } ?? false }
	/// The shown text (snapshot checks).
	var debugText: String? { isShowing ? popup?.string : nil }

	// MARK: Events

	private func mouseWord(_ word: Range<Int>?) {
		askTask?.cancel()
		if let shown, shown.byMouse, isShowing, word != shown.range {
			// Moving towards the popup crosses other words: it closes only if the mouse ends up elsewhere.
			scheduleHideUnlessMouseInside()
		}
		guard let word, word != shown?.range else { return }
		let source = source(at: word.lowerBound)
		guard source != nil || !problems(at: word).isEmpty else { return }
		askTask = Task { [weak self] in
			try? await Task.sleep(for: Self.delay)
			guard !Task.isCancelled, let self, popup?.contains(screenPoint: NSEvent.mouseLocation) != true else { return }
			await ask(source, word: word, byMouse: true)
		}
	}

	private func scheduleHideUnlessMouseInside() {
		hideTask?.cancel()
		hideTask = Task { [weak self] in
			try? await Task.sleep(for: .milliseconds(250))
			guard !Task.isCancelled, let self, let shown, shown.byMouse else { return }
			if popup?.contains(screenPoint: NSEvent.mouseLocation) == true || editor?.mouseWord == shown.range { return }
			close()
		}
	}

	/// Edit › Show Documentation (F1): the symbol at the caret.
	func invoke() {
		guard let editor else { return NSSound.beep() }
		var word = editor.rope.wordRange(at: editor.caret)
		if word.count > 200 { word = editor.caret..<editor.caret }
		let source = source(at: word.lowerBound)
		guard source != nil || !problems(at: word).isEmpty else { return NSSound.beep() }
		askTask?.cancel()
		askTask = Task { [weak self] in await self?.ask(source, word: word, byMouse: false) }
	}

	/// Typing, a click or a caret move.
	func textOrCaretsChanged() {
		askTask?.cancel()
		editor?.mouseWord = nil // the next mouse move over a word starts again
		if isShowing { close() }
	}

	/// Esc while the documentation shows.
	func handle(_ selector: Selector) -> Bool {
		guard isShowing, selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
		close()
		return true
	}

	func close() {
		askTask?.cancel()
		hideTask?.cancel()
		generation += 1
		shown = nil
		popup?.hide()
		for o in observers { NotificationCenter.default.removeObserver(o) }
		observers = []
	}

	// MARK: Request

	/// Whoever documents the file's symbols: its server, else the local index.
	private func source(at offset: Int) -> LocalHover? {
		if editor?.isInNamedString(offset) == true, let local = local?() { return local }
		if let end = endpoint(), end.server.supportsHover {
			return { offset, rope in (try? await end.server.hover(uri: end.uri, offset: offset, in: rope))?.contents }
		}
		return local?()
	}

	private func ask(_ source: LocalHover?, word: Range<Int>, byMouse: Bool) async {
		guard let editor else { return }
		generation += 1
		let gen = generation, rope = editor.rope, version = editor.document.version
		let contents = await source?(word.lowerBound, rope)
		guard gen == generation, let editor = self.editor, editor.document.version == version,
		      !byMouse || editor.mouseWord == word else { return }
		let problems = problems(at: word)
		guard contents != nil || !problems.isEmpty else { return byMouse ? () : NSSound.beep() }
		show(contents, problems: problems, word: word, byMouse: byMouse)
	}

	/// Next Problem (F2): the messages of the problems at the caret below it.
	func showProblems(at d: EditorDiagnostic) {
		guard let editor else { return }
		askTask?.cancel()
		generation += 1
		let here = editor.document.diagnostics.filter { $0.range.lowerBound == d.range.lowerBound }
		show(nil, problems: here.isEmpty ? [d] : here, word: d.range, byMouse: false)
	}

	/// Problems overlapping a word (an empty one at its edges too), most severe first.
	private func problems(at word: Range<Int>) -> [EditorDiagnostic] {
		guard let editor, editor.document.hasDiagnostics else { return [] }
		return editor.document.diagnostics.filter { d in
			d.range.overlaps(word) || d.range.isEmpty && (word.lowerBound...word.upperBound).contains(d.range.lowerBound)
		}.sorted { $0.severity < $1.severity }
	}

	private func show(_ markup: Markup?, problems: [EditorDiagnostic], word: Range<Int>, byMouse: Bool) {
		guard let editor, let window = editor.window else { return }
		hideTask?.cancel()
		let popup = self.popup ?? InfoPopup(accessibilityLabel: Strings.hover.documentation)
		self.popup = popup
		popup.onMouseExit = { [weak self] in self?.scheduleHideUnlessMouseInside() }
		popup.onLink = { [weak self] in self?.openRelated($0) ?? false }
		shown = (word, byMouse)
		shownProblems = problems
		let text = NSMutableAttributedString(attributedString: Self.problemsText(problems))
		if let markup {
			if text.length > 0 { text.append(NSAttributedString(string: "\n\n")) }
			text.append(MarkupText.attributed(markup, codeFont: editor.font, appearance: editor.effectiveAppearance))
		}
		let from = editor.rope.utf16Offset(ofByte: word.lowerBound), to = editor.rope.utf16Offset(ofByte: word.upperBound)
		let rect = editor.firstRect(forCharacterRange: NSRange(location: from, length: to - from), actualRange: nil)
		popup.show(text, at: rect, placement: .below, parent: window)
		if !byMouse {
			NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
				.announcement: String(popup.string.prefix(600)), .priority: NSAccessibilityPriorityLevel.high.rawValue,
			])
		}
		guard observers.isEmpty else { return }
		let center = NotificationCenter.default
		observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.close() }
		})
		if let clip = editor.enclosingScrollView?.contentView {
			clip.postsBoundsChangedNotifications = true
			observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
				MainActor.assumeIsolated { self?.close() }
			})
		}
	}
}

extension HoverController {
	static let relatedScheme = "minoride-related"

	/// A related place of a shown problem: opens it like a jump (Back returns).
	private func openRelated(_ url: URL) -> Bool {
		guard url.scheme == Self.relatedScheme else { return false }
		let parts = (url.host ?? "").split(separator: "-").compactMap { Int($0) }
		guard parts.count == 2, parts[0] < shownProblems.count, parts[1] < shownProblems[parts[0]].related.count else { return true }
		let r = shownProblems[parts[0]].related[parts[1]]
		let position = Position(line: r.line, character: r.character)
		let location = Location(uri: r.url.absoluteString, range: LSPRange(start: position, end: position))
		let encoding = endpoint()?.server.positionEncoding ?? .utf16
		let window = editor?.window?.delegate as? DocumentWindow
		Task { [weak self] in
			guard let target = await NavigationTarget.resolve([location], encoding: encoding).first else { return NSSound.beep() }
			let caret = target.range.lowerBound..<target.range.lowerBound
			window?.recordJump()
			if let editor = self?.editor, editor.document === FileDocument.document(for: target.url)?.text {
				editor.reveal(caret)
			} else {
				(NSApp.delegate as? AppDelegate)?.open(target.url, range: caret, from: window?.project)
			}
		}
		return true
	}

	/// One line per problem: a severity symbol, the message, who reported it (the code links to
	/// its description), then its related places as links.
	static func problemsText(_ problems: [EditorDiagnostic]) -> NSAttributedString {
		let out = NSMutableAttributedString()
		let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
		for (i, d) in problems.enumerated() {
			if i > 0 { out.append(NSAttributedString(string: "\n")) }
			if let image = severityIcon(d.severity, size: font.pointSize) {
				let attachment = NSTextAttachment()
				attachment.image = image
				attachment.bounds = CGRect(x: 0, y: font.descender + 1, width: image.size.width, height: image.size.height)
				out.append(NSAttributedString(attachment: attachment))
				out.append(NSAttributedString(string: " "))
			}
			out.append(NSAttributedString(string: d.message, attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
			let secondary: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.secondaryLabelColor]
			if let source = d.source, !source.isEmpty { out.append(NSAttributedString(string: "  " + source, attributes: secondary)) }
			if let code = d.code, !code.isEmpty {
				var attributes = secondary
				if let link = d.link { attributes[.link] = link }
				out.append(NSAttributedString(string: (d.source?.isEmpty == false ? " " : "  ") + code, attributes: attributes))
			} else if let link = d.link {
				out.append(NSAttributedString(string: "  " + Strings.hover.description, attributes: secondary.merging([.link: link]) { $1 }))
			}
			for (j, r) in d.related.enumerated() {
				out.append(NSAttributedString(string: "\n    " + r.message + "  ", attributes: secondary))
				let place = r.url.lastPathComponent + ":" + String(r.line + 1)
				out.append(NSAttributedString(string: place, attributes: secondary.merging([.link: URL(string: "\(relatedScheme)://\(i)-\(j)") ?? URL(fileURLWithPath: "/")]) { $1 }))
			}
		}
		return out
	}

	/// The symbol of a severity. Its mark stands out from the shape: white on red and blue, black on
	/// orange. Drawn, because a symbol in the title of a button takes the color of the text.
	static func severityIcon(_ severity: EditorDiagnostic.Severity, size: CGFloat) -> NSImage? {
		let color = EditorDiagnostic(range: 0..<0, severity: severity, message: "").color
		let colors: [NSColor] = switch severity {
		case .error, .information: [.white, color]
		case .warning: [.black, color]
		case .hint: [color]
		}
		let (name, label) = severitySymbol(severity)
		guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: label)?
			.withSymbolConfiguration(.init(pointSize: size, weight: .semibold).applying(.init(paletteColors: colors))) else { return nil }
		let image = NSImage(size: symbol.size, flipped: false) { rect in
			symbol.draw(in: rect)
			return true
		}
		image.accessibilityDescription = label
		return image
	}

	/// SF Symbol and spoken name of a severity.
	static func severitySymbol(_ severity: EditorDiagnostic.Severity) -> (String, String) {
		switch severity {
		case .error: ("exclamationmark.circle.fill", Strings.hover.error)
		case .warning: ("exclamationmark.triangle.fill", Strings.hover.warning)
		case .information: ("info.circle.fill", Strings.hover.information)
		case .hint: ("lightbulb", Strings.hover.hint)
		}
	}
}

/// Parameter info: typing a trigger character of the server ("(" or ",", in PHP always these) outside
/// strings and comments, or choosing a function in the completion, shows the signature of the call above the caret, the parameter being
/// typed in bold with its documentation. It follows typing and caret moves and closes when the
/// caret leaves the call or on Esc. Edit › Show Parameter Info (⌃⇧Space) asks at the caret.
@MainActor
final class SignatureHelpController {
	private weak var editor: EditorView?
	private let endpoint: () -> (server: LanguageServer, uri: String)?
	/// Signatures from the app's own index, for files without a server that has them.
	var local: (() -> LocalSignatures?)?
	private var popup: InfoPopup?
	private var help: SignatureHelp?
	private var language: String?
	private var task: Task<Void, Never>?
	private var generation = 0
	private var observers: [NSObjectProtocol] = []

	init(editor: EditorView, endpoint: @escaping () -> (server: LanguageServer, uri: String)?) {
		self.editor = editor
		self.endpoint = endpoint
	}

	var isShowing: Bool { popup?.isVisible ?? false }
	var isAvailable: Bool { source() != nil }
	/// The signature with the active parameter after "→" (snapshot checks).
	var debugText: String? {
		guard isShowing, let help else { return nil }
		let label = help.active.label as NSString
		let param = help.activeParameter.map { help.active.parameters[$0].range }
		return help.active.label + (param.map { " → " + label.substring(with: NSRange(location: $0.lowerBound, length: $0.count)) } ?? "")
	}

	// MARK: Events

	func typed(_ text: String) {
		guard text.utf8.count == 1, let c = text.utf8.first, let editor, let source = source() else { return }
		if source.support.triggerCharacters.contains(c), !editor.typedInStringOrComment(editor.caret) {
			ask(.character(c), source)
		} else if help != nil, source.support.retriggerCharacters.contains(c) {
			ask(.character(c), source)
		}
	}

	/// A completion went in. One of a function leaves the caret between its brackets.
	func completed() {
		guard let editor, editor.caret > 0, editor.rope.byte(at: editor.caret - 1) == UInt8(ascii: "(") else { return }
		typed("(")
	}

	/// Text or caret changed: while the help shows, it is asked again (null closes it).
	func textOrCaretsChanged() {
		guard help != nil, let source = source() else { return }
		ask(.contentChange, source, delay: .milliseconds(40))
	}

	/// Code › Show Parameter Info (⌘P).
	func invoke() {
		guard let source = source() else { return NSSound.beep() }
		ask(.invoked, source, beepIfNone: true)
	}

	/// Esc while the help shows.
	func handle(_ selector: Selector) -> Bool {
		guard isShowing, selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
		close()
		return true
	}

	func close() {
		task?.cancel()
		generation += 1
		help = nil
		popup?.hide()
		for o in observers { NotificationCenter.default.removeObserver(o) }
		observers = []
	}

	// MARK: Request

	private struct Source {
		let support: SignatureHelpSupport
		/// Of the signature in the popup.
		let language: String?
		let find: @MainActor (Int, Rope, SignatureHelpTrigger, SignatureHelp?) async -> SignatureHelp?
	}

	/// The file's server, else the local index.
	private func source() -> Source? {
		if let end = endpoint(), let support = end.server.signatureHelpSupport {
			return Source(support: support, language: editor?.language?.name) { offset, rope, trigger, current in
				try? await end.server.signatureHelp(uri: end.uri, offset: offset, in: rope, trigger: trigger, current: current)
			}
		}
		guard let local = local?() else { return nil }
		return Source(support: .brackets, language: SyntaxLanguage.php.name) { offset, rope, _, _ in await local(offset, rope) }
	}

	private func ask(_ trigger: SignatureHelpTrigger, _ source: Source,
	                 delay: Duration? = nil, beepIfNone: Bool = false) {
		task?.cancel()
		generation += 1
		let gen = generation, current = help
		task = Task { [weak self] in
			if let delay {
				try? await Task.sleep(for: delay)
				guard !Task.isCancelled else { return }
			}
			guard let editor = self?.editor else { return }
			let rope = editor.rope, caret = editor.caret, version = editor.document.version
			let result = await source.find(caret, rope, trigger, current)
			guard let self, gen == generation, let editor = self.editor,
			      editor.document.version == version, editor.caret == caret else { return }
			guard let result else {
				if beepIfNone { NSSound.beep() }
				return close()
			}
			show(result, language: source.language)
		}
	}

	private func show(_ result: SignatureHelp, language: String?) {
		guard let editor, let window = editor.window else { return }
		let announce = help.map { $0.active.label != result.active.label } ?? true
		help = result
		self.language = language
		let popup = self.popup ?? InfoPopup(accessibilityLabel: Strings.hover.parameterInfo)
		self.popup = popup
		popup.show(Self.text(result, language: language, font: editor.font, appearance: editor.effectiveAppearance),
		           at: caretRect(), placement: .above, parent: window)
		if announce {
			NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested, userInfo: [
				.announcement: result.active.label, .priority: NSAccessibilityPriorityLevel.medium.rawValue,
			])
		}
		guard observers.isEmpty else { return }
		let center = NotificationCenter.default
		observers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.close() }
		})
		if let clip = editor.enclosingScrollView?.contentView {
			clip.postsBoundsChangedNotifications = true
			observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
				MainActor.assumeIsolated { self?.followScroll() }
			})
		}
	}

	private func caretRect() -> NSRect {
		guard let editor else { return .zero }
		let utf16 = editor.rope.utf16Offset(ofByte: editor.caret)
		return editor.firstRect(forCharacterRange: NSRange(location: utf16, length: 0), actualRange: nil)
	}

	/// The help follows the caret. It hides while the caret is out of view.
	private func followScroll() {
		guard let popup, let help, let editor, let window = editor.window,
		      let clip = editor.enclosingScrollView?.contentView else { return }
		let rect = caretRect()
		let visible = window.convertToScreen(clip.convert(clip.bounds, to: nil))
		if visible.contains(NSPoint(x: rect.minX, y: rect.midY)) {
			if popup.isVisible { popup.move(to: rect) } else { show(help, language: language) }
		} else {
			popup.hide()
		}
	}

	/// The signature in the editor font with the active parameter in bold, "2/3" before it when
	/// there are several. Below it the parameter's documentation and the first paragraph of the
	/// signature's.
	static func text(_ help: SignatureHelp, language: String?, font: NSFont, appearance: NSAppearance) -> NSAttributedString {
		let signature = help.active
		let out = NSMutableAttributedString()
		if help.signatures.count > 1 {
			out.append(NSAttributedString(string: "\(help.activeSignature + 1)/\(help.signatures.count)  ",
			                              attributes: [.font: font, .foregroundColor: NSColor.secondaryLabelColor]))
		}
		let colored = MarkupText.code(signature.label, language: language, font: font, appearance: appearance, isNameBold: false)
		let label = NSMutableAttributedString(attributedString: colored)
		var docs: [MarkupBlock] = []
		if let index = help.activeParameter {
			let param = signature.parameters[index]
			if !param.range.isEmpty, param.range.upperBound <= label.length {
				let bold = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
				label.addAttributes([.font: bold, .underlineStyle: NSUnderlineStyle.single.rawValue],
				                    range: NSRange(location: param.range.lowerBound, length: param.range.count))
			}
			docs += param.documentation?.blocks ?? []
		}
		out.append(label)
		if let first = signature.documentation?.blocks.first(where: { if case .code = $0 { false } else { true } }) {
			switch first {
			case .markdown(let s): docs.append(.markdown(firstParagraph(s)))
			case .plain(let s): docs.append(.plain(firstParagraph(s)))
			case .code: break
			}
		}
		if !docs.isEmpty { MarkupText.append(docs, to: out, codeFont: font, appearance: appearance) }
		return out
	}

	private static func firstParagraph(_ s: String) -> String {
		String(s.components(separatedBy: "\n\n").first ?? s)
	}
}
