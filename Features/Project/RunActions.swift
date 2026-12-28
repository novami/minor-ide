import AppKit

/// What Run Again repeats. A configuration is looked up again, it may have been edited.
enum LastRun: Equatable {
	case request(ProjectRun.Request)
	case configuration(UUID)
}

/// The Run menu: the commands of `ProjectRun` in tabs of the project's terminal.
extension DocumentWindow {
	@objc func runFile(_ sender: Any?) {
		if let url = document.url { run(.file(url)) }
	}

	@objc func runTests(_ sender: Any?) { run(.tests) }

	/// All tests, then the lines they ran are marked in the editor.
	@objc func runTestsWithCoverage(_ sender: Any?) { run(.coverage) }
	@objc func hideCoverage(_ sender: Any?) { project?.testResults.hideCoverage() }

	@objc func runFileTests(_ sender: Any?) {
		if let url = document.url { run(.testFile(url)) }
	}

	@objc func runTestAtCursor(_ sender: Any?) {
		if let request = testRequestAtCursor() { run(request) }
	}

	/// The failed tests of the last run once more, all others stay out.
	@objc func runFailedTests(_ sender: Any?) {
		guard let project, project.isTrusted, saveBeforeRun(project), let terminal = showTerminal() else { return }
		project.testResults.runFailed(in: terminal)
		terminal.focus()
	}

	@objc func runAgain(_ sender: Any?) {
		switch project?.lastRun {
		case .request(let request): run(request)
		case .configuration(let id): if let found = configuration(id) { run(found) }
		case nil: break
		}
	}

	@objc func runComposerInstall(_ sender: Any?) { run(.composer("install")) }
	@objc func runComposerUpdate(_ sender: Any?) { run(.composer("update")) }

	@objc func runComposerScript(_ sender: NSMenuItem) {
		if let name = sender.representedObject as? String { run(.composerScript(name)) }
	}

	/// Whether a Run menu item applies, nil for other actions.
	func validateRunItem(_ action: Selector?) -> Bool? {
		let project = project.flatMap { $0.isTrusted ? $0 : nil }
		let file = document.url.flatMap { url in project?.contains(url) == true || project != nil && ScratchFiles.contains(url) ? url : nil }
		switch action {
		case #selector(runFile(_:)): return file.map(ProjectRun.canRun) ?? false
		case #selector(profileFile(_:)): return file.map(ProjectRun.canProfile) ?? false
		case #selector(hideCoverage(_:)): return project?.testResults.hasCoverage == true
		case #selector(runTests(_:)), #selector(runTestsWithCoverage(_:)): return project.map { ProjectRun.canTest($0.url) } ?? false
		case #selector(runFileTests(_:)):
			guard let project, let file else { return false }
			return ProjectRun.canTest(file: file, root: project.url)
		case #selector(runTestOfItem(_:)), #selector(debugTestOfItem(_:)): return project != nil
		case #selector(runTestAtCursor(_:)): return testRequestAtCursor() != nil
		case #selector(runFailedTests(_:)): return project?.testResults.hasFailures == true
		case #selector(runAgain(_:)):
			// A configuration may have been removed meanwhile.
			if case .configuration(let id) = project?.lastRun { return configuration(id) != nil }
			return project?.lastRun != nil
		case #selector(runComposerInstall(_:)), #selector(runComposerUpdate(_:)), #selector(runComposerScript(_:)):
			return project.map { ProjectRun.isComposerProject($0.url) } ?? false
		case #selector(setUpPHPFormatter(_:)): return project != nil
		default: return nil
		}
	}

	/// `onSuccess` is called once the last command ends without an error. A `configuration` adds
	/// its arguments, `variables` are the values of its variables.
	func run(_ request: ProjectRun.Request, configuration: RunConfiguration? = nil, variables: [String: String] = [:],
	         offersPackage: Bool = true, onSuccess: (@MainActor () -> Void)? = nil) {
		guard let project, project.isTrusted, saveBeforeRun(project) else { return }
		// Run Again repeats the program or the tests, not an installation.
		if let configuration {
			project.lastRun = .configuration(configuration.id)
		} else if case .composerRequire = request {} else {
			project.lastRun = .request(request)
		}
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
				var missing: (at: Int, package: String, program: String, arguments: [String])?
				for i in commands.indices where commands[i].suite == .vitest {
					let package = NodePackage(folder: commands[i].directory), root = project.url
					let found = await Task.detached(priority: .userInitiated) { package.isInstalledForLinux ? package.container(in: root, environment: environment) : nil }.value
					guard project.isTrusted, window.isVisible else { return }
					switch found {
					case .success(let container): commands[i].container = container
					case .failure(let failure): return showRunProblem(failure.message)
					case nil: break
					}
					if commands[i].measuresCoverage, let lacks = package.missingCoverage(in: root) {
						commands[i].measuresCoverage = false
						if missing == nil { missing = (i, lacks.package, lacks.program, lacks.arguments) }
					}
				}
				if let missing, offersPackage {
					let command = commands[missing.at], choice = await askForPackage(missing.package, "\(missing.program) \(missing.arguments.joined(separator: " "))", in: command.directory)
					guard project.isTrusted, window.isVisible, choice != .alertThirdButtonReturn else { return }
					if choice == .alertFirstButtonReturn {
						// The container has a program of its own.
						guard let program = command.container == nil ? login.which(missing.program) : missing.program else { return showRunProblem(Strings.run.notFound(tool: missing.program)) }
						var install = ProjectRun.Command(title: missing.program + " " + missing.arguments[0], executable: program, arguments: missing.arguments, directory: command.directory)
						install.container = command.container
						guard let terminal = showTerminal() else { return }
						terminal.run(install.contained(), environment: environment) { [weak self] status in
							if status == 0 { self?.run(request, offersPackage: false, onSuccess: onSuccess) }
						}
						return terminal.focus()
					}
				}
				if let configuration { commands = configuration.applied(to: commands) }
				let environment = environment.merging(variables) { $1 }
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

	private func askForPackage(_ package: String, _ command: String, in folder: URL) async -> NSApplication.ModalResponse {
		let alert = NSAlert()
		alert.messageText = Strings.coverage.needsPackage(package: package)
		alert.informativeText = Strings.coverage.needsPackageInfo(folder: folder.lastPathComponent, command: command)
		alert.addButton(withTitle: Strings.coverage.installAndRun)
		alert.addButton(withTitle: Strings.coverage.runWithout)
		alert.addButton(withTitle: Strings.common.cancel)
		return await alert.beginSheetModal(for: window)
	}

	/// The tools read the files from disk. False (with a message) when one cannot be saved
	/// without asking.
	func saveBeforeRun(_ project: Project) -> Bool {
		guard let name = project.saveEditedFiles() else { return true }
		showRunProblem(Strings.run.saveFirst(name: name))
		return false
	}

	func showRunProblem(_ message: String) {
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
		addItem(.separator())
		item(Strings.composer.check, #selector(DocumentWindow.checkComposerPackages(_:)))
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
