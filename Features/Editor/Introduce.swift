import AppKit

/// Extract Constant (⌥⌘C), Extract Property (⌥⌘F) and Extract Parameter (⌥⌘P) of the selected PHP expression.
extension CodeActionController {
	var canIntroduce: Bool {
		guard let editor, isPHP?() == true, localIntroduce?() != nil else { return false }
		return !editor.selections.primary.range.isEmpty
	}

	func introduce(_ kind: PHPIntroduce.Kind) {
		guard canIntroduce, let editor, let window = editor.window, let local = localIntroduce?() else { return NSSound.beep() }
		let rope = editor.rope, version = editor.document.version
		let selection = editor.selections.primary.range
		// Other files may change too, so the changes are shown first.
		if kind == .parameter { return rename(with: { _, rope in try await local.parameter(selection, rope) }) }
		Task { [weak self] in
			do {
				let plan = try await local.member(kind, selection, rope)
				guard let self, let editor = self.editor, editor.document.version == version, window.attachedSheet == nil else { return }
				askName(plan, version: version, in: window)
			} catch {
				guard let window = self?.editor?.window, window.attachedSheet == nil else { return }
				WorkspaceEditor.report((error as? RPCError)?.message ?? error.localizedDescription, in: window)
			}
		}
	}

	private func askName(_ plan: PHPIntroduce, version: Int, in window: NSWindow, name: String? = nil, everywhere: Bool = false,
	                     problem: String? = nil) {
		let question = IntroduceQuestion(plan, name: name, everywhere: everywhere, problem: problem)
		question.alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, let self, let editor = self.editor else { return }
			guard editor.document.version == version else { return WorkspaceEditor.report(Strings.codeActions.fileChanged, in: window) }
			do {
				editor.replace(try plan.edits(name: question.name, everywhere: question.everywhere))
			} catch {
				// A name that is taken or invalid asks again with the same text.
				self.askName(plan, version: version, in: window, name: question.name, everywhere: question.everywhere,
				             problem: (error as? PHPIntroduce.Refusal)?.message)
			}
		}
	}
}

/// Asks for the name of a new constant or property.
@MainActor
struct IntroduceQuestion {
	let alert = NSAlert()
	private let field: NSTextField
	private let all: NSButton?

	var name: String { field.stringValue.trimmingCharacters(in: .whitespaces) }
	var everywhere: Bool { all?.state == .on }

	init(_ plan: PHPIntroduce, name: String? = nil, everywhere: Bool = false, problem: String? = nil) {
		let isConstant = plan.kind == .constant
		alert.messageText = (isConstant ? Strings.menu.extractConstant : Strings.menu.extractProperty).replacingOccurrences(of: "…", with: "")
		alert.informativeText = problem ?? (isConstant ? Strings.refactor.introduceConstantName : Strings.refactor.introducePropertyName)
		field = NSTextField(string: name ?? (isConstant ? "" : "$") + plan.suggestedName)
		field.frame = NSRect(x: 0, y: 0, width: 360, height: 24)
		if plan.occurrences > 1 {
			let all = NSButton(checkboxWithTitle: Strings.refactor.introduceEverywhere(count: plan.occurrences), target: nil, action: nil)
			all.state = everywhere ? .on : .off
			all.frame = NSRect(x: 0, y: 0, width: 360, height: 20)
			field.setFrameOrigin(NSPoint(x: 0, y: 28))
			let box = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 52))
			box.addSubview(field)
			box.addSubview(all)
			alert.accessoryView = box
			self.all = all
		} else {
			alert.accessoryView = field
			all = nil
		}
		alert.addButton(withTitle: Strings.common.ok)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
	}
}
