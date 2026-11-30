import Foundation

/// The watched expressions of a project, kept in the app's preferences.
nonisolated public struct WatchStore {
	private static let key = "Watches"
	private let project: String
	private let defaults: UserDefaults

	public init(project: URL, defaults: UserDefaults = .standard) {
		self.project = project.standardizedFileURL.path
		self.defaults = defaults
	}

	public var all: [String] { defaults.dictionary(forKey: Self.key)?[project] as? [String] ?? [] }

	public func set(_ expressions: [String]) {
		var projects = defaults.dictionary(forKey: Self.key) ?? [:]
		projects[project] = expressions.isEmpty ? nil : expressions
		defaults.set(projects, forKey: Self.key)
	}
}
