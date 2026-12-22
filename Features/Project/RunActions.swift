import AppKit

/// The Run menu: the commands of `ProjectRun` in tabs of the project's terminal.
extension DocumentWindow {
	@objc func runFile(_ sender: Any?) {
		if let url = document.url { run(.file(url)) }
	}

	@objc func runTests(_ sender: Any?) { run(.tests) }

	@objc func runFileTests(_ sender: Any?) {
		if let url = document.url { run(.testFile(url)) }
	}

	@objc func runAgain(_ sender: Any?) {
		if let request = project?.lastRun { run(request) }
	}

	@objc func runComposerInstall(_ sender: Any?) { run(.composer("install")) }
	@objc func runComposerUpdate(_ sender: Any?) { run(.composer("update")) }

	@objc func runComposerScript(_ sender: NSMenuItem) {
		if let name = sender.representedObject as? String { run(.composerScript(name)) }
	}

	/// Whether a Run menu item applies, nil for other actions.
	func validateRunItem(_ action: Selector?) -> Bool? {
		let project = project.flatMap { $0.isTrusted ? $0 : nil }
		let file = document.url.flatMap { url in project?.contains(url) == true ? url : nil }
		switch action {
		case #selector(runFile(_:)): return file.map(ProjectRun.canRun) ?? false
		case #selector(runTests(_:)): return project.map { ProjectRun.canTest($0.url) } ?? false
		case #selector(runFileTests(_:)):
			guard let project, let file else { return false }
			return ProjectRun.canTest(file: file, root: project.url)
		case #selector(runAgain(_:)): return project?.lastRun != nil
		case #selector(runComposerInstall(_:)), #selector(runComposerUpdate(_:)), #selector(runComposerScript(_:)):
			return project.map { ProjectRun.isComposerProject($0.url) } ?? false
		case #selector(setUpPHPFormatter(_:)): return project != nil
		default: return nil
		}
	}

	/// `onSuccess` is called once the last command ends without an error.
	func run(_ request: ProjectRun.Request, onSuccess: (@MainActor () -> Void)? = nil) {
		guard let project, project.isTrusted, saveBeforeRun(project) else { return }
		// Run Again repeats the program or the tests, not an installation.
		if case .composerRequire = request {} else { project.lastRun = request }
		Task {
			let (login, environment) = await project.toolEnvironment()
			// The project may have been closed or restricted meanwhile.
			guard project.isTrusted, window.isVisible else { return }
			// A project using PHP in a container finds it and Composer there.
			let service = project.phpService
			let which = { (tool: String) in
				service != nil && ["php", "composer"].contains(tool) ? tool : login.which(tool)
			}
			switch ProjectRun.commands(request, root: project.url, which: which) {
			case .success(var commands):
				if service != nil, commands.contains(where: \.needsPHP) {
					let found = await project.phpContainer(login: login, environment: environment)
					guard project.isTrusted, window.isVisible else { return }
					switch found {
					case .success(let container):
						for i in commands.indices where commands[i].needsPHP { commands[i].container = container }
					case .failure(let failure): return showRunProblem(failure.message)
					}
				}
				guard let terminal = showTerminal() else { return }
				if commands.contains(where: { $0.suite != nil }) { project.testResults.clear() }
				for (i, command) in commands.enumerated() {
					let isLast = i == commands.count - 1
					if command.suite != nil {
						project.testResults.run(command, in: terminal, environment: environment)
					} else {
						terminal.run(command.contained(), environment: environment) { status in
							if status == 0, isLast { onSuccess?() }
						}
					}
				}
				terminal.focus()
			case .failure(let failure):
				let message = switch failure {
				case .notFound(let tool): Strings.run.notFound(tool: tool)
				case .noTests: Strings.run.noTests
				case .notRunnable: Strings.run.notRunnable
				}
				showRunProblem(message)
			}
		}
	}

	/// The tools read the files from disk. False (with a message) when one cannot be saved
	/// without asking.
	func saveBeforeRun(_ project: Project) -> Bool {
		guard let name = project.saveEditedFiles() else { return true }
		showRunProblem(Strings.run.saveFirst(name: name))
		return false
	}

	private func showRunProblem(_ message: String) {
		let alert = NSAlert()
		alert.messageText = message
		alert.beginSheetModal(for: window)
	}
}

/// Run › Composer, with the scripts of the project in front, read each time it opens.
@MainActor
final class ComposerMenu: NSMenu, NSMenuDelegate {
	nonisolated init() { super.init(title: "Composer") }

	@available(*, unavailable)
	required nonisolated init(coder: NSCoder) { fatalError("not supported") }

	override nonisolated init(title: String) { super.init(title: title) }

	func menuNeedsUpdate(_ menu: NSMenu) {
		removeAllItems()
		item("composer install", #selector(DocumentWindow.runComposerInstall(_:)))
		item("composer update", #selector(DocumentWindow.runComposerUpdate(_:)))
		let window = NSApp.target(forAction: #selector(DocumentWindow.runComposerInstall(_:))) as? DocumentWindow
		guard let project = window?.project, project.isTrusted else { return }
		let scripts = ProjectRun.composerScripts(project.url)
		if !scripts.isEmpty { addItem(.separator()) }
		for name in scripts {
			item(name, #selector(DocumentWindow.runComposerScript(_:))).representedObject = name
		}
	}

	/// No item has a shortcut, so key events need not fill the menu.
	func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
	                          action: UnsafeMutablePointer<Selector?>) -> Bool {
		false
	}
}
