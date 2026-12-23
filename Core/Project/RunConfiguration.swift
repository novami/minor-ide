import Foundation

/// A run the user named: what to start, with which arguments and environment variables. Saved
/// in the project's personal `.minoride/local.json`, so read it in trusted projects only.
/// Values of secret variables are never part of it: they live in the Keychain.
nonisolated public struct RunConfiguration: SavedItem, Equatable {
	public enum Kind: String, Codable, Sendable, CaseIterable {
		case file, tests, composerScript
	}

	public struct Variable: Codable, Equatable, Sendable {
		public var name: String
		/// Empty for a secret one.
		public var value: String
		public var isSecret: Bool

		public init(name: String, value: String, isSecret: Bool = false) {
			self.name = name
			self.value = value
			self.isSecret = isSecret
		}
	}

	public enum Problem: Equatable, Sendable {
		case noName, noTarget
		/// A quote or a backslash is left open.
		case unclosedArguments
		/// Arguments are visible to every program of this Mac and are stored in a file.
		case secretArguments
		case variableName(String)
		case repeatedVariable(String)
	}

	public var id = UUID()
	public var name = ""
	public var kind = Kind.file
	/// The file inside the project, or the Composer script. Empty means all tests.
	public var target = ""
	/// As typed.
	public var arguments = ""
	public var variables: [Variable] = []

	public init() {}

	public static func store(_ project: URL) -> SavedItemStore<RunConfiguration> {
		SavedItemStore(storeURL: SavedItemStore<RunConfiguration>.projectURL(project), key: "runConfigurations")
	}

	/// Keychain account of the values of the secret variables.
	public var secretsID: String { "run." + id.uuidString }

	/// What keeps it from being saved or run.
	public var problem: Problem? {
		if name.isEmpty { return .noName }
		if target.isEmpty, kind != .tests { return .noTarget }
		guard let words = DebugArguments.split(arguments) else { return .unclosedArguments }
		if DebugArguments.masked(words) != words { return .secretArguments }
		var names: Set<String> = []
		for variable in variables {
			guard variable.name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else { return .variableName(variable.name) }
			guard names.insert(variable.name).inserted else { return .repeatedVariable(variable.name) }
		}
		return nil
	}

	/// The file it runs, nil for another kind and for a path leading out of the project.
	public func file(in root: URL) -> URL? {
		guard kind != .composerScript, !target.isEmpty else { return nil }
		let file = root.appendingPathComponent(target).standardizedFileURL
		return file.path.hasPrefix(root.standardizedFileURL.path + "/") ? file : nil
	}

	public func request(in root: URL) -> ProjectRun.Request? {
		switch kind {
		case .file: file(in: root).map { .file($0) }
		case .tests: target.isEmpty ? .tests : file(in: root).map { .testFile($0) }
		case .composerScript: .composerScript(target)
		}
	}

	/// The commands of its request with its name, arguments and variables.
	public func applied(to commands: [ProjectRun.Command]) -> [ProjectRun.Command] {
		let words = DebugArguments.split(arguments) ?? []
		return commands.map { command in
			var command = command.named(commands.count == 1 ? name : "\(name) (\(command.title))",
			                            // Composer takes what comes before `--` as its own options.
			                            adding: kind == .composerScript && !words.isEmpty ? ["--"] + words : words)
			command.variables = variables.map(\.name)
			return command
		}
	}
}
