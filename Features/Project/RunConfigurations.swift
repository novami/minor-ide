import AppKit

/// Saving and running the project's run configurations: `.minoride/local.json` without the
/// values of secret variables, those in the Keychain (see `SavedSecrets`), one item for each
/// configuration.
enum RunConfigurations {
	struct MissingSecret: LocalizedError {
		let name: String
		var errorDescription: String? { Strings.runConfiguration.missingSecret(name: name) }
	}

	static func load(_ project: Project) -> [RunConfiguration] {
		project.isTrusted ? RunConfiguration.store(project.url).load() : []
	}

	/// `typed` has the new values of secret variables by name, `kept` the names under which the
	/// other ones are saved.
	static func save(_ configuration: RunConfiguration, typed: [String: String], kept: [String: String], project: Project) async throws {
		let scope = SavedScope.project(project.url)
		var secrets = typed
		if !kept.isEmpty {
			let saved = await savedSecrets(configuration, in: scope)
			for (name, old) in kept {
				guard let value = saved[old] else { throw MissingSecret(name: name) }
				secrets[name] = value
			}
		}
		guard project.isTrusted else { return }
		if secrets.isEmpty {
			// The Keychain is left alone when it never held anything of the configuration.
			let old = load(project).first { $0.id == configuration.id }
			if old?.variables.contains(where: \.isSecret) == true {
				try await SavedSecrets.remove(configuration.secretsID, in: scope)
			}
		} else {
			let text = String(bytes: try JSONEncoder().encode(secrets), encoding: .utf8)
			try await SavedSecrets.store(text, configuration.secretsID, in: scope, from: nil)
		}
		guard project.isTrusted else { return }
		try RunConfiguration.store(project.url).save(configuration)
	}

	static func remove(_ configuration: RunConfiguration, project: Project) async throws {
		guard project.isTrusted else { return }
		try RunConfiguration.store(project.url).remove(id: configuration.id)
		guard configuration.variables.contains(where: \.isSecret) else { return }
		try await SavedSecrets.remove(configuration.secretsID, in: .project(project.url))
	}

	/// The values of the variables, those of the secret ones from the Keychain.
	static func variables(_ configuration: RunConfiguration, project: Project) async throws -> [String: String] {
		var values: [String: String] = [:]
		let needsSecrets = configuration.variables.contains(where: \.isSecret)
		let secrets = needsSecrets ? await savedSecrets(configuration, in: .project(project.url)) : [:]
		for variable in configuration.variables {
			guard let value = variable.isSecret ? secrets[variable.name] : variable.value else {
				throw MissingSecret(name: variable.name)
			}
			values[variable.name] = value
		}
		return values
	}

	private static func savedSecrets(_ configuration: RunConfiguration, in scope: SavedScope) async -> [String: String] {
		let text = await SavedSecrets.password(configuration.secretsID, in: scope)
		return text.flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
	}

	static func canDebug(_ configuration: RunConfiguration) -> Bool {
		guard configuration.kind == .file else { return false }
		let name = configuration.target.lowercased()
		return name.hasSuffix(".php") || (name.hasSuffix(".go") && !name.hasSuffix("_test.go"))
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
				if let target = DebugTarget(file: file, tests: false) {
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
