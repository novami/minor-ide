import Foundation

/// The watched expressions of a project, kept in the app's preferences; one that seems to
/// hold a secret is left out.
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
		let kept = expressions.filter { !DebugArguments.isSecret(expression: $0) }
		projects[project] = kept.isEmpty ? nil : kept
		defaults.set(projects, forKey: Self.key)
	}
}
