import AppKit

extension PHPExtractMethod.Refusal {
	var message: String {
		switch self {
		case .noStatements: Strings.refactor.extractMethodNoStatements
		case .notInFunction: Strings.refactor.extractMethodNotInFunction
		case .insideClosure: Strings.refactor.extractMethodInClosure
		case .controlFlow: Strings.refactor.extractMethodControlFlow
		case .scopeAccess: Strings.refactor.extractMethodScope
		case .reference: Strings.refactor.extractMethodReference
		case .notExtractable: Strings.refactor.extractMethodNotExtractable
		case .invalidName: Strings.refactor.extractMethodInvalidName
		case .taken: Strings.refactor.extractMethodTaken
		}
	}
}

/// Extract Method (⌥⌘M): the selected PHP statements become a new method or function.
extension CodeActionController {
	var canExtractMethod: Bool {
		guard let editor, isPHP?() == true else { return false }
		return !editor.selections.primary.range.isEmpty
	}

	func extractMethod() {
		guard canExtractMethod, let editor, let window = editor.window else { return NSSound.beep() }
		let rope = editor.rope, version = editor.document.version
		let selection = editor.selections.primary.range
		let index = self.index?()
		Task { [weak self] in
			let source = rope.bytes(in: 0..<rope.byteCount)
			let prepared = await Task.detached(priority: .userInitiated) {
				Result { try PHPExtractMethod.prepare(source: source, selection: selection, index: index) }
			}.value
			guard let self, let editor = self.editor, editor.document.version == version else { return }
			switch prepared {
			case .failure(let error):
				WorkspaceEditor.report((error as? PHPExtractMethod.Refusal)?.message ?? error.localizedDescription, in: window)
			case .success(let plan):
				self.askMethodName(plan, version: version, in: window)
			}
		}
	}

	private func askMethodName(_ plan: PHPExtractMethod, version: Int, in window: NSWindow, name: String? = nil, problem: String? = nil) {
		let alert = NSAlert()
		alert.messageText = Strings.menu.extractMethod.replacingOccurrences(of: "…", with: "")
		alert.informativeText = problem ?? Strings.refactor.extractMethodName
		let field = NSTextField(string: name ?? plan.suggestedName)
		field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
		alert.accessoryView = field
		alert.addButton(withTitle: Strings.common.ok)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, let self, let editor = self.editor else { return }
			guard editor.document.version == version else { return WorkspaceEditor.report(Strings.codeActions.fileChanged, in: window) }
			do {
				editor.replace(try plan.edits(name: field.stringValue))
			} catch let refusal as PHPExtractMethod.Refusal {
				self.askMethodName(plan, version: version, in: window, name: field.stringValue, problem: refusal.message)
			} catch {}
		}
	}
}
