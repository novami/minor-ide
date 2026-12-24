import Foundation

/// The breakpoints of a project (files by path, 0-based lines), kept in the app's
/// preferences: nothing is written into the project. A condition or message that seems to hold a secret
/// stays in memory until the app quits.
@MainActor
public struct BreakpointStore {
	private static let linesKey = "Breakpoints", conditionsKey = "BreakpointConditions", messagesKey = "BreakpointMessages", exceptionsKey = "ExceptionBreakpoints"
	/// Those breakpoints, by project, file and line.
	private static var unsaved: [String: [String: [Int: Breakpoint]]] = [:]
	private let project: String
	private let defaults: UserDefaults

	public init(project: URL, defaults: UserDefaults = .standard) {
		self.project = project.standardizedFileURL.path
		self.defaults = defaults
	}

	public var all: [String: [Breakpoint]] {
		let lines = (defaults.dictionary(forKey: Self.linesKey)?[project] as? [String: [Int]]) ?? [:]
		func texts(_ key: String) -> [String: [String: String]] { (defaults.dictionary(forKey: key)?[project] as? [String: [String: String]]) ?? [:] }
		let conditions = texts(Self.conditionsKey), messages = texts(Self.messagesKey)
		return Dictionary(uniqueKeysWithValues: lines.map { path, lines in
			(path, lines.map { line in
				Self.unsaved[project]?[path]?[line]
					?? Breakpoint(line: line, condition: conditions[path]?[String(line)] ?? "", log: messages[path]?[String(line)] ?? "")
			})
		})
	}

	/// Whether PHP stops where an exception is thrown.
	public var stopsOnExceptions: Bool {
		get { (defaults.stringArray(forKey: Self.exceptionsKey) ?? []).contains(project) }
		nonmutating set {
			let others = (defaults.stringArray(forKey: Self.exceptionsKey) ?? []).filter { $0 != project }
			defaults.set(newValue ? others + [project] : others, forKey: Self.exceptionsKey)
		}
	}

	public func breakpoints(of file: URL) -> [Breakpoint] { all[file.standardizedFileURL.path] ?? [] }

	public func set(_ breakpoints: [Breakpoint], of file: URL) {
		var files = all
		let path = file.standardizedFileURL.path
		files[path] = breakpoints.isEmpty ? nil : breakpoints
		func isSecret(_ breakpoint: Breakpoint) -> Bool {
			DebugArguments.isSecret(expression: breakpoint.condition) || DebugArguments.isSecret(expression: breakpoint.log)
		}
		let secret = breakpoints.filter(isSecret)
		Self.unsaved[project, default: [:]][path] = Dictionary(uniqueKeysWithValues: secret.map { ($0.line, $0) })
		store(files.mapValues { $0.map(\.line) }, forKey: Self.linesKey)
		for (key, text) in [(Self.conditionsKey, \Breakpoint.condition), (Self.messagesKey, \Breakpoint.log)] {
			store(files.compactMapValues { list in
				let texts = list.filter { !$0[keyPath: text].isEmpty && !isSecret($0) }.map { (String($0.line), $0[keyPath: text]) }
				return texts.isEmpty ? nil : Dictionary(uniqueKeysWithValues: texts)
			}, forKey: key)
		}
	}

	private func store<Value>(_ files: [String: Value], forKey key: String) {
		var projects = defaults.dictionary(forKey: key) ?? [:]
		projects[project] = files.isEmpty ? nil : files
		defaults.set(projects, forKey: key)
	}
}
