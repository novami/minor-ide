import Foundation

/// The breakpoints of a project (files by path, 0-based lines), kept in the app's
/// preferences: nothing is written into the project. A condition that seems to hold a secret
/// stays in memory until the app quits.
@MainActor
public struct BreakpointStore {
	private static let linesKey = "Breakpoints", conditionsKey = "BreakpointConditions", exceptionsKey = "ExceptionBreakpoints"
	/// Those conditions, by project, file and line.
	private static var unsaved: [String: [String: [Int: String]]] = [:]
	private let project: String
	private let defaults: UserDefaults

	public init(project: URL, defaults: UserDefaults = .standard) {
		self.project = project.standardizedFileURL.path
		self.defaults = defaults
	}

	public var all: [String: [Breakpoint]] {
		let lines = (defaults.dictionary(forKey: Self.linesKey)?[project] as? [String: [Int]]) ?? [:]
		let conditions = (defaults.dictionary(forKey: Self.conditionsKey)?[project] as? [String: [String: String]]) ?? [:]
		return Dictionary(uniqueKeysWithValues: lines.map { path, lines in
			(path, lines.map { line in
				Breakpoint(line: line, condition: Self.unsaved[project]?[path]?[line] ?? conditions[path]?[String(line)] ?? "")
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
		let secret = breakpoints.filter { DebugArguments.isSecret(expression: $0.condition) }
		Self.unsaved[project, default: [:]][path] = Dictionary(uniqueKeysWithValues: secret.map { ($0.line, $0.condition) })
		store(files.mapValues { $0.map(\.line) }, forKey: Self.linesKey)
		store(files.compactMapValues { list in
			let conditions = list.filter { !$0.condition.isEmpty && !DebugArguments.isSecret(expression: $0.condition) }
				.map { (String($0.line), $0.condition) }
			return conditions.isEmpty ? nil : Dictionary(uniqueKeysWithValues: conditions)
		}, forKey: Self.conditionsKey)
	}

	private func store<Value>(_ files: [String: Value], forKey key: String) {
		var projects = defaults.dictionary(forKey: key) ?? [:]
		projects[project] = files.isEmpty ? nil : files
		defaults.set(projects, forKey: key)
	}
}
