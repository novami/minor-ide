import AppKit

nonisolated extension PHPExtractVariable.Refusal {
	var message: String {
		switch self {
		case .noExpression: Strings.refactor.extractNoExpression
		case .notExtractable: Strings.refactor.extractNotExtractable
		case .conditional: Strings.refactor.extractConditional
		case .loop: Strings.refactor.extractLoop
		case .noBlock: Strings.refactor.extractNoBlock
		case .assignmentTarget: Strings.refactor.extractAssignmentTarget
		case .inString: Strings.refactor.extractInString
		case .sideEffects: Strings.refactor.extractSideEffects
		case .invalidName: Strings.refactor.extractInvalidName
		case .taken: Strings.refactor.extractTaken
		}
	}
}

/// Extract Variable (⌥⌘V): the selected PHP expression becomes `$name = …;` before its statement.
extension CodeActionController {
	var canExtractVariable: Bool {
		guard let editor, isPHP?() == true else { return false }
		return !editor.selections.primary.range.isEmpty
	}

	func extractVariable() {
		guard canExtractVariable, let editor, let window = editor.window else { return NSSound.beep() }
		let rope = editor.rope, version = editor.document.version
		let selection = editor.selections.primary.range
		Task { [weak self] in
			let source = rope.bytes(in: 0..<rope.byteCount)
			let prepared = await Task.detached(priority: .userInitiated) {
				Result { try PHPExtractVariable.prepare(source: source, selection: selection) }
			}.value
			guard let self, let editor = self.editor, editor.document.version == version else { return }
			switch prepared {
			case .failure(let error):
				WorkspaceEditor.report((error as? PHPExtractVariable.Refusal)?.message ?? error.localizedDescription, in: window)
			case .success(let plan):
				self.askName(plan, version: version, in: window)
			}
		}
	}

	private func askName(_ plan: PHPExtractVariable, version: Int, in window: NSWindow, name: String? = nil, problem: String? = nil) {
		let alert = NSAlert()
		alert.messageText = Strings.menu.extractVariable.replacingOccurrences(of: "…", with: "")
		alert.informativeText = problem ?? Strings.refactor.extractName
		let field = NSTextField(string: "$" + (name ?? plan.suggestedName).trimmingCharacters(in: CharacterSet(charactersIn: "$")))
		field.frame = NSRect(x: 0, y: 0, width: 360, height: 24)
		alert.accessoryView = field
		alert.addButton(withTitle: Strings.common.ok)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, let self, let editor = self.editor else { return }
			guard editor.document.version == version else { return WorkspaceEditor.report(Strings.codeActions.fileChanged, in: window) }
			do {
				editor.replace(try plan.edits(name: field.stringValue))
			} catch let refusal as PHPExtractVariable.Refusal {
				// A name that is taken or invalid asks again with the same text.
				self.askName(plan, version: version, in: window, name: field.stringValue, problem: refusal.message)
			} catch {}
		}
	}
}
