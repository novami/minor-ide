import AppKit

/// The debugging commands of the Run menu.
extension DocumentWindow {
	@objc func debugFile(_ sender: Any?) { debug(tests: false) }
	@objc func debugFileTests(_ sender: Any?) { debug(tests: true) }
	@objc func debugTestAtCursor(_ sender: Any?) {
		if let target = testAtCursor() { debug(target) }
	}

	/// Asks for the arguments of the file's program, remembers them and debugs it.
	@objc func debugWithArguments(_ sender: Any?) {
		if let target = debugTarget(tests: false) { askArguments(for: target) }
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
		case #selector(debugWithArguments(_:)): return debugTarget(tests: false) != nil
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

	private func testAtCursor() -> DebugTarget? {
		guard debugTarget(tests: true) != nil, let url = document.url, url.lastPathComponent.hasSuffix("_test.go") else {
			return nil
		}
		let editor = focusedPane.editor, rope = editor.document.rope
		let line = rope.line(containing: editor.caret)
		let source = rope.string(in: 0..<rope.lineRange(line).upperBound)
		return DebugTarget.testName(in: source, line: line).flatMap { DebugTarget.test($0, file: url) }
	}

	private func debug(tests: Bool) {
		guard let target = debugTarget(tests: tests) else { return }
		if tests { return debug(target) }
		let text = DebugArguments().text(of: target.directory)
		// Saved only when it could be split.
		debug(target.with(arguments: DebugArguments.split(text) ?? []))
	}

	private func debug(_ target: DebugTarget) {
		guard let project, project.isTrusted, saveBeforeRun(project) else { return }
		showDebugger()
		project.debugger.start(target)
	}

	private func askArguments(for target: DebugTarget, text: String? = nil, problem: String? = nil) {
		let alert = NSAlert()
		alert.messageText = Strings.debug.argumentsTitle(folder: target.directory.lastPathComponent)
		alert.informativeText = problem ?? Strings.debug.argumentsDetail
		let field = NSTextField(string: text ?? DebugArguments().text(of: target.directory))
		field.frame = NSRect(x: 0, y: 0, width: 360, height: 24)
		field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
		field.setAccessibilityLabel(Strings.debug.arguments)
		alert.accessoryView = field
		alert.addButton(withTitle: Strings.debug.start)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard response == .alertFirstButtonReturn, let self else { return }
				let text = field.stringValue.trimmingCharacters(in: .whitespaces)
				guard let arguments = DebugArguments.split(text) else {
					// After this sheet is gone.
					DispatchQueue.main.async {
						self.askArguments(for: target, text: text, problem: Strings.debug.argumentsUnclosed)
					}
					return
				}
				DebugArguments().set(text, of: target.directory)
				self.debug(target.with(arguments: arguments))
			}
		}
	}
}
