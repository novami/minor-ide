#if DEBUG
import AppKit

extension LanguageServices {
	/// The same for a component of Vue, where two servers answer. Types at the start of its template and undoes it.
	private func checkVue(_ editor: EditorView, _ pane: EditorPane) {
		func wait(_ seconds: Double = 12, _ done: () -> Bool) {
			let deadline = Date().addingTimeInterval(seconds)
			while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
		}
		wait { server?.companion?.server.isRunning == true }
		wait(3) { false }
		print("vue:", server?.companion?.server.isRunning == true, "language:", editor.language?.name ?? "none")
		print("problems at first:", editor.document.diagnostics.count { $0.severity == .error || $0.severity == .warning })
		let original = editor.rope
		guard let tag = original.string.range(of: "<template>\n") else { return }
		let place = original.string[..<tag.upperBound].utf8.count
		func complete(_ before: String, _ typed: String, _ after: String, choose: String? = nil) {
			editor.replace([(place..<place, before + after + "\n")])
			editor.setSelections(SelectionSet(caret: place + before.utf8.count))
			for character in typed { editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
			wait(6) { pane.completion?.isShowing == true }
			let shown = pane.completion?.isShowing == true
			_ = editor.commandInterceptor?(#selector(NSResponder.insertNewline(_:)))
			wait(2) { false }
			let line = editor.rope.string.utf8.dropFirst(place).prefix { $0 != 0x0A }
			print("typed", before + typed, "shown:", shown, "→", String(line) ?? "", "| imports:", editor.rope.string.split(separator: "\n").count { $0.hasPrefix("import") })
			while editor.rope.byteCount != original.byteCount || editor.rope.string != original.string { editor.undo(nil) }
		}
		complete("<", "AcademyLin", "")
		complete("<button ", "@clic", ">a</button>")
		complete("<p ", "v-i", "></p>")
		complete("<p>{{ m.", "setT", " }}</p>")
		complete("<p :title=\"m.", "err", "\"></p>")
		editor.replace([(place..<place, "<p>{{ m.nope }}</p>\n<style>\n")])
		editor.replace([(editor.rope.byteCount..<editor.rope.byteCount, "\n<style>.a { colr: red; }</style>\n")])
		wait { Set(editor.document.diagnostics.compactMap(\.source)).count > 1 }
		for problem in editor.document.diagnostics.prefix(6) { print("problem:", problem.severity, problem.source ?? "", problem.message.prefix(80)) }
		while editor.rope.string != original.string { editor.undo(nil) }
		wait(3) { false }
		if let button = original.string.range(of: "<button") {
			editor.setSelections(SelectionSet(caret: original.string[..<button.lowerBound].utf8.count + 3))
			pane.hover?.invoke()
			wait(6) { pane.hover?.isShowing == true }
			print("hover:", pane.hover?.debugText?.replacingOccurrences(of: "\n", with: " | ").prefix(200) ?? "none")
		}
		Task { try? await pane.codeActions?.format(range: nil, timeout: 10) }
		wait(3) { false }
		let lines = Set(original.string.split(separator: "\n"))
		print("format changes:", editor.rope.string.split(separator: "\n").filter { !lines.contains($0) }.prefix(5))
		print("problems at last:", editor.document.diagnostics.count { $0.severity == .error || $0.severity == .warning })
		for line in log.suffix(12) { print("  ", line.prefix(200)) }
	}

	/// The same for TypeScript: installs the server when it is missing, then types into the file and leaves it.
	func checkTypeScript(_ window: DocumentWindow) {
		let editor = window.editor, pane = window.focusedPane
		func wait(_ seconds: Double = 25, _ done: () -> Bool) {
			let deadline = Date().addingTimeInterval(seconds)
			while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
		}
		func type(_ text: String) {
			for character in text { editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0)) }
		}
		wait { ![.idle, .locating].contains(status) }
		print("status:", status, "|", window.shell.statusBar.summary)
		if status == .missing(canInstall: true) {
			install()
			wait(60) { status != .installing }
		}
		wait { status == .server(.running) && !progress.isActive && editor.document.hasSemanticTokens }
		print("server:", status, "tokens:", editor.document.hasSemanticTokens)
		window.window.makeFirstResponder(editor)
		if editor.document.language?.name == SyntaxLanguage.vue.name { return checkVue(editor, pane) }
		let start = editor.rope.byteCount
		editor.replace([(start..<start, "\nfunction minorideTarget(first: number, second: string) { return first }\nconst minorideText = 'a'\nminorideTarget('no', 'b')\n")])
		wait { editor.document.diagnostics.contains { $0.severity == .error } }
		for problem in editor.document.diagnostics.prefix(4) { print("problem:", problem.severity, problem.code ?? "", problem.message.prefix(90), problem.source ?? "") }
		editor.setSelections(SelectionSet(caret: editor.rope.byteCount))
		type("minorideText.toUpp")
		wait(8) { pane.completion?.isShowing == true }
		_ = editor.commandInterceptor?(#selector(NSResponder.insertNewline(_:)))
		type("(")
		print("completed:", editor.rope.string.split(separator: "\n").last.map(String.init) ?? "")
		type(")\nnextTic")
		wait(8) { pane.completion?.isShowing == true }
		_ = editor.commandInterceptor?(#selector(NSResponder.insertNewline(_:)))
		wait(4) { editor.rope.string.contains("nextTick") && editor.rope.string.contains("from 'vue'") }
		print("imported:", editor.rope.string.split(separator: "\n").filter { $0.contains("'vue'") }, editor.rope.string.split(separator: "\n").last.map(String.init) ?? "")
		type("\nminorideTarget(")
		wait(8) { pane.signatureHelp?.isShowing == true }
		print("parameters:", pane.signatureHelp?.debugText ?? "none")
		let call = editor.rope.byteCount - "minorideTarget(".utf8.count + 3
		editor.setSelections(SelectionSet(caret: call))
		pane.hover?.invoke()
		wait(8) { pane.hover?.isShowing == true }
		print("hover:", pane.hover?.debugText?.replacingOccurrences(of: "\n", with: " | ") ?? "none")
		pane.navigation?.jump(.definition)
		wait(8) { editor.rope.string(in: editor.rope.wordRange(at: editor.caret)) == "minorideTarget" && editor.caret < call }
		print("definition:", editor.rope.string(in: editor.rope.wordRange(at: editor.caret)), editor.caret < call)
		window.showCallHierarchy(nil)
		wait(4) { false }
		print("symbols:", { () -> Int in
			var count = -1
			Task { count = await workspaceSymbols("minorideTarget").count }
			wait(8) { count >= 0 }
			return count
		}())
		while editor.rope.byteCount != start { editor.undo(nil) }
		let before = editor.rope
		Task { try? await pane.codeActions?.format(range: nil, timeout: 10) }
		wait(4) { false }
		print("format changed:", editor.rope.byteCount != before.byteCount, "problems:", editor.document.diagnostics.count { $0.severity == .error })
		for line in log { print("  ", line.prefix(220)) }
		Self.unusedDelay = .seconds(1)
		if let other = project?.url.appendingPathComponent("index.html") { (NSApp.delegate as? AppDelegate)?.open(other, line: nil, from: project) }
		wait(3) { false }
		print("in a hidden tab:", status)
		if let doc = FileDocument.all.first(where: { $0.url?.pathExtension == "ts" }) {
			doc.text.views.first?.replace([(0..<0, "const minorideBad: number = 'a'\n")])
			wait(8) { !problems.isEmpty }
			print("problems listed:", problems.count)
			doc.text.views.forEach { doc.text.detach($0) }
		}
		scheduleSync()
		wait(0.5) { false }
		print("after closing:", problems.count)
		wait(8) { status == .idle }
		print("stopped without a file:", status, FileDocument.all.compactMap { $0.url?.lastPathComponent })
		wait(4) { false }
	}

	/// Snapshot check: waits for gopls to settle, edits `editor` in memory and asks for its
	/// symbols. Prints the state, the symbols and the end of the log.
	func checkForSnapshot(_ editor: EditorView, url: URL, pane: EditorPane, usages: UsagesPanel) {
		let completion = pane.completion, navigation = pane.navigation
		func wait(_ done: () -> Bool) {
			let deadline = Date().addingTimeInterval(15)
			while !done() && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
		}
		wait { status == .server(.running) && !progress.isActive }
		print("language server:", status, progress.text ?? "")
		wait { editor.document.hasSemanticTokens }
		let colored = (0..<editor.rope.lineCount).flatMap { line in editor.document.semanticTokens(line: line).map { "\(line):\($0.start)\($0.kind)" } }
		print("semantic tokens:", colored.count, colored.prefix(12).joined(separator: " "))
		editor.replace([(editor.rope.byteCount..<editor.rope.byteCount, "\nfunc minorideCheck() {}\n")])
		var names: [String] = []
		let uri = Self.uri(url)
		wait {
			Task { names = ((try? await server?.request("textDocument/documentSymbol", ["textDocument": ["uri": .string(uri)]]))?.arrayValue ?? []).compactMap { $0["name"]?.stringValue } }
			RunLoop.main.run(until: Date().addingTimeInterval(0.3))
			return names.contains("minorideCheck")
		}
		print("symbols:", names.suffix(5))
		editor.undo(nil)
		// Completion through the popup: an unimported package, accepted with Return.
		let end = editor.rope.byteCount
		editor.replace([(end..<end, "\nfunc minorideComplete() {\n\t_ = strings.ToUpp\n}\n")])
		editor.setSelections(SelectionSet(caret: editor.rope.byteCount - 3))
		editor.showCompletions(nil)
		wait { completion?.isShowing == true }
		_ = editor.commandInterceptor?(#selector(NSResponder.insertNewline(_:)))
		let text = editor.rope.string
		print("completion:", completion?.isShowing == false, text.split(separator: "\n").suffix(3).joined(separator: " | "),
		      "import added:", text.contains("\"strings\""))
		editor.undo(nil)
		editor.undo(nil)
		// Typing starts it: a word, then a trigger character.
		let e2 = editor.rope.byteCount
		editor.replace([(e2..<e2, "\nfunc minorideTyped() {\n\t\n}\n")])
		editor.setSelections(SelectionSet(caret: editor.rope.byteCount - 3))
		for c in "strin" { editor.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)) }
		wait { completion?.isShowing == true }
		let word = completion?.isShowing == true
		for c in "gs." { editor.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)) }
		wait { completion?.isShowing == true }
		print("typed: word", word, "dot", completion?.isShowing == true)
		_ = editor.commandInterceptor?(#selector(NSResponder.cancelOperation(_:)))
		for _ in 0..<4 { editor.undo(nil) }
		// Not in a comment, also at its end.
		let e3 = editor.rope.byteCount
		editor.replace([(e3..<e3, "\n// ")])
		for c in "strin" { editor.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)) }
		RunLoop.main.run(until: Date().addingTimeInterval(1))
		print("in comment:", completion?.isShowing == true)
		for _ in 0..<3 { editor.undo(nil) }
		// Jumps: the call to its declaration, the declaration (⌘+click) to its only usage, usages to the panel.
		let e4 = editor.rope.byteCount
		editor.replace([(e4..<e4, "\nfunc minorideTarget() {}\n\nfunc minorideNav() { minorideTarget() }\n")])
		let declaration = e4 + "\nfunc ".utf8.count
		let call = e4 + "\nfunc minorideTarget() {}\n\nfunc minorideNav() { ".utf8.count
		editor.setSelections(SelectionSet(caret: call + 3))
		navigation?.jump(.definition)
		wait { editor.caret == declaration }
		print("definition:", editor.caret == declaration)
		let window = editor.window?.delegate as? DocumentWindow
		window?.navigateBack(nil)
		let back = editor.caret == call + 3
		window?.navigateForward(nil)
		print("back:", back, "forward:", editor.caret == declaration)
		_ = editor.onNavigate?(declaration + 2)
		wait { editor.caret == call }
		print("declaration click → usage:", editor.caret == call)
		navigation?.findUsages()
		RunLoop.main.run(until: Date().addingTimeInterval(0.1))
		wait { !usages.isSearching }
		print("usages:", usages.statusText, usages.rowsForSnapshot)
		// The list follows edits of the file.
		editor.replace([(0..<0, "\n")])
		print("usages after edit:", usages.rowsForSnapshot.dropFirst().map { $0.prefix(9) })
		editor.undo(nil)
		editor.undo(nil)
		// Into the standard library: a tab of this project, and gopls has the file.
		let e5 = editor.rope.byteCount
		editor.replace([(e5..<e5, "\nfunc minorideStd() { fmt.Println() }\n")])
		editor.setSelections(SelectionSet(caret: editor.rope.byteCount - "Println() }\n".utf8.count + 2))
		navigation?.jump(.definition)
		var std: FileDocument?
		wait {
			std = FileDocument.all.first { $0.url?.lastPathComponent == "print.go" }
			return std.map { endpoint(for: $0) != nil } ?? false
		}
		print("standard library:", std?.url?.path ?? "not opened", "served:", std.map { endpoint(for: $0) != nil } ?? false)
		let stdWindow = std?.text.views.first?.window?.delegate as? DocumentWindow
		let before = editor.caret
		editor.setSelections(SelectionSet(caret: 0))
		stdWindow?.navigateBack(nil)
		print("back from the standard library:", stdWindow != nil && editor.caret == before,
		      "tab in front:", editor.window?.isKeyWindow == true)
		editor.undo(nil)
		// Documentation under the resting mouse, then parameter info while typing a call.
		let e6 = editor.rope.byteCount
		editor.replace([(e6..<e6, "\n// minorideDoc says *hi*.\nfunc minorideDoc(a int, b string) {}\n\nfunc minorideCall() { minorideDoc }\n")])
		let callEnd = editor.rope.byteCount - " }\n".utf8.count
		let symbol = editor.rope.wordRange(at: callEnd - 2)
		// Let semantic tokens and diagnostics for the edit arrive first: each redraw looks up the
		// word under the real mouse again, which is not over the simulated word.
		RunLoop.main.run(until: Date().addingTimeInterval(1.5))
		editor.window?.displayIfNeeded()
		editor.mouseWord = symbol
		editor.onMouseWord?(symbol)
		wait { pane.hover?.isShowing == true }
		print("hover:", pane.hover?.debugText?.replacingOccurrences(of: "\n", with: " | ") ?? "none")
		editor.setSelections(SelectionSet(caret: callEnd))
		print("hover closes on caret move:", pane.hover?.isShowing == false)
		for c in "(1, " { editor.insertText(String(c), replacementRange: NSRange(location: NSNotFound, length: 0)) }
		wait { pane.signatureHelp?.debugText?.hasSuffix("b string") == true }
		print("parameter info:", pane.signatureHelp?.debugText ?? "none")
		_ = editor.commandInterceptor?(#selector(NSResponder.cancelOperation(_:)))
		print("parameter info closes on Esc:", pane.signatureHelp?.isShowing == false)
		for _ in 0..<5 { editor.undo(nil) }
		print("text restored:", editor.rope.byteCount == e6)
		// Diagnostics: an undefined call, an edit above it while gopls works, F2, the Problems panel.
		let e7 = editor.rope.byteCount
		editor.replace([(e7..<e7, "\nfunc minorideBad() { minorideMissing() }\n")])
		let doc = editor.document
		if let scroll = editor.enclosingScrollView, let strip = editor.diagnosticStrip {
			let f = { (r: NSRect) in "x \(Int(r.minX))–\(Int(r.maxX))" }
			print("strip:", strip.isHidden ? "hidden" : f(strip.frame), "scroller:", scroll.verticalScroller.map { f($0.frame) } ?? "none",
			      "clip:", f(scroll.contentView.frame), "insets:", scroll.contentView.contentInsets.left, scroll.contentView.contentInsets.right,
			      "editor width:", Int(editor.frame.width), "scroll width:", Int(scroll.frame.width))
		}
		wait { doc.diagnostics.contains { $0.message.contains("minorideMissing") } }
		editor.replace([(0..<0, "\n")])
		let bad = doc.diagnostics.first { $0.message.contains("minorideMissing") }
		print("diagnostic:", bad.map { "\($0.severity) \($0.message) at “\(editor.rope.string(in: $0.range))”" } ?? "none")
		RunLoop.main.run(until: Date().addingTimeInterval(1))
		print("after edit:", doc.diagnostics.first { $0.message.contains("minorideMissing") }.map { editor.rope.string(in: $0.range) } ?? "none")
		editor.setSelections(SelectionSet(caret: e7))
		(editor.window?.delegate as? DocumentWindow)?.nextProblem(nil)
		print("F2:", editor.rope.string(in: editor.caret..<min(editor.caret + 15, editor.rope.byteCount)), "popup:",
		      pane.hover?.debugText ?? "none")
		if let problems = project?.problems {
			RunLoop.main.run(until: Date().addingTimeInterval(0.3))
			print("problems:", problems.statusText, problems.rowsForSnapshot.filter { $0.contains("minoride") })
		}
		editor.undo(nil)
		editor.undo(nil)
		wait { !doc.diagnostics.contains { $0.message.contains("minorideMissing") } }
		print("diagnostic gone after undo:", !doc.diagnostics.contains { $0.message.contains("minorideMissing") }, "text restored:", editor.rope.byteCount == e7)
		// Quick actions on an undefined call, then renaming a function and its call.
		let e8 = editor.rope.byteCount
		editor.replace([(e8..<e8, "\nfunc minorideFixMe() { minorideCreated(1) }\n")])
		let missing = e8 + "\nfunc minorideFixMe() { ".utf8.count
		wait { doc.diagnostics.contains { $0.message.contains("minorideCreated") } }
		editor.setSelections(SelectionSet(caret: missing + 2))
		var found: (actions: [CodeAction], offset: Int, version: Int)?
		var asked = false
		Task { found = await pane.codeActions?.actionsAtCaret(); asked = true }
		wait { asked }
		print("quick actions:", found?.actions.map { ($0.isQuickFix ? "fix: " : "") + $0.title } ?? ["none"])
		if let found, let fix = found.actions.first(where: \.isQuickFix) {
			pane.codeActions?.perform(fix, version: found.version)
			wait { editor.rope.byteCount > e8 + 60 }
			print("after fix:", editor.rope.string(in: e8..<editor.rope.byteCount).replacingOccurrences(of: "\n", with: " | ").prefix(160))
			editor.undo(nil)
		}
		editor.undo(nil)
		let e9 = editor.rope.byteCount
		editor.replace([(e9..<e9, "\nfunc minorideOld() {}\n\nfunc minorideUser() { minorideOld() }\n")])
		editor.setSelections(SelectionSet(caret: e9 + "\nfunc minorideO".utf8.count))
		RunLoop.main.run(until: Date().addingTimeInterval(0.5))
		pane.codeActions?.rename()
		wait { pane.codeActions?.renameSheet != nil }
		if let sheet = pane.codeActions?.renameSheet {
			sheet.type("minorideNew")
			wait { sheet.isReady }
			print("rename preview:", sheet.statusText, sheet.rowsForSnapshot)
			sheet.confirm()
			print("renamed:", editor.rope.string(in: e9..<editor.rope.byteCount).replacingOccurrences(of: "\n", with: " | "),
			      "sheet closed:", pane.codeActions?.renameSheet == nil)
			editor.undo(nil)
		} else {
			print("rename: no sheet")
		}
		editor.undo(nil)
		print("text restored:", editor.rope.byteCount == e8)
		// A gopls crash: the server restarts and serves the open file again.
		if let pid = server?.processIdentifier {
			kill(pid, SIGKILL)
			wait { server?.processIdentifier != pid && status == .server(.running) && !progress.isActive }
			var served = false
			Task { served = !(((try? await server?.request("textDocument/documentSymbol", ["textDocument": ["uri": .string(uri)]]))?.arrayValue ?? []).isEmpty) }
			wait { served }
			print("after crash:", status, "served:", served)
		}
		for line in log.suffix(8) { print("  ", line) }
	}
}
#endif
