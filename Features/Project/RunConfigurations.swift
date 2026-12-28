import AppKit

/// Saving and running the project's run configurations (see `RunConfiguration`). The values of
/// secret variables are in the Keychain (see `SavedSecrets`), one item for each configuration.
enum RunConfigurations {
	struct MissingSecret: LocalizedError {
		let name: String
		var errorDescription: String? { Strings.runConfiguration.missingSecret(name: name) }
	}

	static func load(_ project: Project) -> [RunConfiguration] {
		project.isTrusted ? RunConfiguration.all(in: project.url) : []
	}

	/// `typed` has the new values of secret variables by name, `kept` the names under which the
	/// other ones are saved. One of those may have no value on this Mac yet.
	static func save(_ configuration: RunConfiguration, typed: [String: String], kept: [String: String], project: Project) async throws {
		let old = load(project).first { $0.id == configuration.id }
		let before = Set(old?.variables.filter(\.isSecret).map(\.name) ?? [])
		// The Keychain is left alone when nothing changes there.
		if !typed.isEmpty || Set(kept.keys) != before || kept.contains(where: { $0 != $1 }) {
			var secrets = typed
			if !kept.isEmpty {
				let saved = try await savedSecrets(configuration, project: project)
				for (name, old) in kept { secrets[name] = saved[old] }
			}
			guard project.isTrusted else { return }
			let scope = SavedScope.project(project.url)
			if !secrets.isEmpty {
				let text = String(bytes: try JSONEncoder().encode(secrets), encoding: .utf8)
				try await SavedSecrets.store(text, configuration.secretsID, in: scope, from: nil)
			} else if !before.isEmpty {
				try await SavedSecrets.remove(configuration.secretsID, in: scope)
			}
		}
		guard project.isTrusted else { return }
		try configuration.save(in: project.url)
	}

	static func remove(_ configuration: RunConfiguration, project: Project) async throws {
		guard project.isTrusted else { return }
		try configuration.remove(from: project.url)
		guard configuration.variables.contains(where: \.isSecret) else { return }
		try await SavedSecrets.remove(configuration.secretsID, in: .project(project.url))
	}

	/// The secret variables without a value on this Mac, as in a configuration of a colleague.
	static func missingSecrets(_ configuration: RunConfiguration, project: Project) async -> Set<String> {
		let names = Set(configuration.variables.filter(\.isSecret).map(\.name))
		guard !names.isEmpty, let saved = try? await savedSecrets(configuration, project: project) else { return [] }
		return names.subtracting(saved.keys)
	}

	/// Whether Git leaves out the file with the shared ones.
	static func isSharingIgnored(_ project: Project) async -> Bool {
		guard project.isTrusted, project.gitHead != nil, let git = await ToolsModel.shared.gitTool() else { return false }
		let folder = project.url
		return await Task.detached {
			// A repository around the project was never trusted.
			guard let root = git.repositoryRoot(of: folder), GitPanel.isInside(root, folder) else { return false }
			return git.ignores(RunConfiguration.sharedPath, in: folder)
		}.value
	}

	/// The values of the variables, those of the secret ones from the Keychain.
	static func variables(_ configuration: RunConfiguration, project: Project) async throws -> [String: String] {
		var values: [String: String] = [:]
		let needsSecrets = configuration.variables.contains(where: \.isSecret)
		let secrets = needsSecrets ? try await savedSecrets(configuration, project: project) : [:]
		for variable in configuration.variables {
			guard let value = variable.isSecret ? secrets[variable.name] : variable.value else {
				throw MissingSecret(name: variable.name)
			}
			values[variable.name] = value
		}
		return values
	}

	private static func savedSecrets(_ configuration: RunConfiguration, project: Project) async throws -> [String: String] {
		let text = try await SavedSecrets.saved(configuration.secretsID, in: .project(project.url))
		return text.flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
	}

	static func canDebug(_ configuration: RunConfiguration) -> Bool {
		let name = configuration.target.lowercased()
		if configuration.kind == .tests { return JSTests.isTestFile((name as NSString).lastPathComponent) }
		guard configuration.kind == .file else { return false }
		return name.hasSuffix(".php") || ProjectRun.isScript(URL(fileURLWithPath: name)) || (name.hasSuffix(".go") && !name.hasSuffix("_test.go"))
	}

	static func explanation(_ problem: RunConfiguration.Problem) -> String {
		switch problem {
		case .noName: Strings.runConfiguration.noName
		case .noTarget: Strings.runConfiguration.noTarget
		case .unclosedArguments: Strings.debug.argumentsUnclosed
		case .secretArguments: Strings.runConfiguration.secretArguments
		case .variableName(let name):
			name.isEmpty ? Strings.runConfiguration.noVariableName : Strings.runConfiguration.variableName(name: name)
		case .repeatedVariable(let name): Strings.runConfiguration.repeatedVariable(name: name)
		}
	}
}

extension DocumentWindow {
	@objc func editRunConfigurations(_ sender: Any?) {
		guard let project, project.isTrusted, window.attachedSheet == nil else { return }
		RunConfigurationsSheet(project: project, file: document.url) { [weak self] configuration, debug in
			self?.run(configuration, debug: debug)
		}.present(on: window)
	}

	@objc func runConfiguration(_ sender: NSMenuItem) { start(sender, debug: false) }
	@objc func debugConfiguration(_ sender: NSMenuItem) { start(sender, debug: true) }

	private func start(_ item: NSMenuItem, debug: Bool) {
		guard let id = item.representedObject as? UUID, let found = configuration(id) else { return }
		run(found, debug: debug)
	}

	func configuration(_ id: UUID) -> RunConfiguration? {
		project.flatMap { RunConfigurations.load($0).first { $0.id == id } }
	}

	/// Whether an item of the Configurations menu applies, nil for other actions.
	func validateConfigurationItem(_ action: Selector?) -> Bool? {
		switch action {
		case #selector(editRunConfigurations(_:)), #selector(runConfiguration(_:)), #selector(debugConfiguration(_:)):
			project?.isTrusted == true
		default: nil
		}
	}

	func run(_ configuration: RunConfiguration, debug: Bool = false) {
		guard let project, project.isTrusted else { return }
		// The file is edited by hand too.
		if let problem = configuration.problem { return showRunProblem(RunConfigurations.explanation(problem)) }
		let file = configuration.file(in: project.url)
		guard let request = configuration.request(in: project.url), configuration.target.isEmpty
			|| configuration.kind == .composerScript
			|| file.map({ project.containsResolved($0) && FileManager.default.fileExists(atPath: $0.path) }) == true else {
			return showRunProblem(Strings.runConfiguration.missingFile(path: configuration.target))
		}
		Task {
			do {
				let variables = try await RunConfigurations.variables(configuration, project: project)
				guard project.isTrusted, window.isVisible else { return }
				guard debug, let file, RunConfigurations.canDebug(configuration) else {
					return run(request, configuration: configuration, variables: variables)
				}
				guard saveBeforeRun(project) else { return }
				let arguments = DebugArguments.split(configuration.arguments) ?? []
				showDebugger()
				if configuration.kind == .tests || ProjectRun.isScript(file) {
					project.debugger.start(node: request, configuration: configuration, variables: variables)
				} else if let target = DebugTarget(file: file, tests: false) {
					project.debugger.start(target.with(arguments: arguments), variables: variables)
				} else {
					project.debugger.start(php: .file(file, arguments: arguments), variables: variables)
				}
			} catch {
				showRunProblem(error.localizedDescription)
			}
		}
	}
}

/// Run › Configurations of the project in front, read each time it opens. Option debugs those
/// that can be.
@MainActor
final class RunConfigurationsMenu: NSMenu, NSMenuDelegate {
	nonisolated init() { super.init(title: "Configurations") }

	@available(*, unavailable)
	required nonisolated init(coder: NSCoder) { fatalError("not supported") }

	override nonisolated init(title: String) { super.init(title: title) }

	func menuNeedsUpdate(_ menu: NSMenu) {
		let window = NSApp.target(forAction: #selector(DocumentWindow.editRunConfigurations(_:))) as? DocumentWindow
		fill(window?.project.map(RunConfigurations.load) ?? [])
		MenuIcons.apply(to: menu) // made anew after those of the menu bar
	}

	func fill(_ configurations: [RunConfiguration]) {
		removeAllItems()
		for configuration in configurations {
			item(configuration.name, #selector(DocumentWindow.runConfiguration(_:)), "", []).representedObject = configuration.id
			guard RunConfigurations.canDebug(configuration) else { continue }
			let debug = item(Strings.runConfiguration.debugNamed(name: configuration.name), #selector(DocumentWindow.debugConfiguration(_:)))
			debug.representedObject = configuration.id
			debug.isAlternate = true
			debug.keyEquivalentModifierMask = .option
		}
		if !configurations.isEmpty { addItem(.separator()) }
		item(Strings.runConfiguration.edit.withEllipsis, #selector(DocumentWindow.editRunConfigurations(_:)))
	}

	/// No item has a shortcut, so key events need not fill the menu.
	func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
	                          action: UnsafeMutablePointer<Selector?>) -> Bool {
		false
	}
}
