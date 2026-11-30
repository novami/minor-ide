import AppKit

/// The debugging commands of the Run menu.
extension DocumentWindow {
	@objc func debugFile(_ sender: Any?) { debug(tests: false) }
	@objc func debugFileTests(_ sender: Any?) { debug(tests: true) }
	@objc func debugTestAtCursor(_ sender: Any?) {
		if let target = testAtCursor() { debug(target) }
	}

	/// Asks for the arguments of the file's program, or of its tests in a test file, and
	/// debugs with them.
	@objc func debugWithArguments(_ sender: Any?) {
		guard let target = argumentsTarget() else { return }
		let store = DebugArguments()
		var text = store.text(of: target.directory, mode: target.mode)
		if target.mode == .tests { text = DebugArguments.testLine(remembered: text, pattern: testPattern()) }
		askArguments(for: target, text: text, remember: !store.isPrivate(target.directory, mode: target.mode))
	}

	@objc func debugContinue(_ sender: Any?) { project?.debugger.step(.resume) }
	@objc func debugPause(_ sender: Any?) { project?.debugger.pause() }
	@objc func debugStepOver(_ sender: Any?) { project?.debugger.step(.over) }
	@objc func debugStepInto(_ sender: Any?) { project?.debugger.step(.into) }
	@objc func debugStepOut(_ sender: Any?) { project?.debugger.step(.out) }
	@objc func debugStop(_ sender: Any?) { project?.debugger.stop() }

	/// Whether a debugging item applies; nil for other actions.
	func validateDebugItem(_ action: Selector?) -> Bool? {
		let state = project?.debugger.state ?? .idle
		let isPaused = if case .paused = state { true } else { false }
		switch action {
		case #selector(debugFile(_:)): return debugTarget(tests: false) != nil
		case #selector(debugFileTests(_:)): return debugTarget(tests: true) != nil
		case #selector(debugTestAtCursor(_:)): return testAtCursor() != nil
		case #selector(debugWithArguments(_:)): return argumentsTarget() != nil
		case #selector(debugContinue(_:)), #selector(debugStepOver(_:)), #selector(debugStepInto(_:)),
		     #selector(debugStepOut(_:)):
			return isPaused
		case #selector(debugPause(_:)): return state == .running
		case #selector(debugStop(_:)): return state != .idle
		default: return nil
		}
	}

	private func debugTarget(tests: Bool) -> DebugTarget? {
		guard let project, project.isTrusted, let url = document.url, project.contains(url) else { return nil }
		return DebugTarget(file: url, tests: tests)
	}

	private var isTestFile: Bool { document.url?.lastPathComponent.hasSuffix("_test.go") == true }

	private func argumentsTarget() -> DebugTarget? { debugTarget(tests: isTestFile) }

	/// The `-test.run` pattern of the test at the caret.
	private func testPattern() -> String? {
		let editor = focusedPane.editor, rope = editor.document.rope
		return GoTestLocator.pattern(in: rope.string, line: rope.line(containing: editor.caret))
	}

	private func testAtCursor() -> DebugTarget? {
		guard isTestFile, debugTarget(tests: true) != nil, let url = document.url else { return nil }
		let editor = focusedPane.editor, rope = editor.document.rope
		return DebugTarget.test(in: rope.string, line: rope.line(containing: editor.caret), file: url)
	}

	private func debug(tests: Bool) {
		guard let target = debugTarget(tests: tests) else { return }
		if tests { return debug(target) }
		let store = DebugArguments()
		// Saved only when it could be split.
		debug(target.with(arguments: DebugArguments.split(store.text(of: target.directory)) ?? [],
		                  hidden: store.isPrivate(target.directory)))
	}

	private func debug(_ target: DebugTarget) {
		guard let project, project.isTrusted, saveBeforeRun(project) else { return }
		showDebugger()
		project.debugger.start(target)
	}

	private func askArguments(for target: DebugTarget, text: String, remember: Bool, problem: String? = nil) {
		let alert = NSAlert()
		let folder = target.directory.lastPathComponent
		alert.messageText = target.mode == .tests ? Strings.debug.testArgumentsTitle(folder: folder)
			: Strings.debug.argumentsTitle(folder: folder)
		alert.informativeText = problem ?? (target.mode == .tests ? Strings.debug.testArgumentsDetail
			: Strings.debug.argumentsDetail)
		let field = NSTextField(string: text)
		field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
		field.setAccessibilityLabel(Strings.debug.arguments)
		let box = NSButton(checkboxWithTitle: Strings.debug.rememberArguments, target: nil, action: nil)
		box.state = remember ? .on : .off
		field.frame = NSRect(x: 0, y: 26, width: 420, height: 24)
		box.frame = NSRect(x: 0, y: 0, width: 420, height: 20)
		let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 50))
		accessory.addSubview(field)
		accessory.addSubview(box)
		alert.accessoryView = accessory
		alert.addButton(withTitle: Strings.debug.start)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard response == .alertFirstButtonReturn, let self else { return }
				let text = field.stringValue.trimmingCharacters(in: .whitespaces), remember = box.state == .on
				guard let arguments = DebugArguments.split(text) else {
					// After this sheet is gone.
					DispatchQueue.main.async {
						self.askArguments(for: target, text: text, remember: remember,
						                  problem: Strings.debug.argumentsUnclosed)
					}
					return
				}
				DebugArguments().set(text, of: target.directory, mode: target.mode, remember: remember)
				self.debug(target.with(arguments: arguments, hidden: !remember))
			}
		}
	}
}
