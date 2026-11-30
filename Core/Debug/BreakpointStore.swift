import Foundation

/// The breakpoints of a project (files by path, 0-based lines), kept in the app's
/// preferences: nothing is written into the project.
nonisolated public struct BreakpointStore {
	private static let key = "Breakpoints"
	private let project: String
	private let defaults: UserDefaults

	public init(project: URL, defaults: UserDefaults = .standard) {
		self.project = project.standardizedFileURL.path
		self.defaults = defaults
	}

	public var all: [String: [Int]] {
		(defaults.dictionary(forKey: Self.key)?[project] as? [String: [Int]]) ?? [:]
	}

	public func lines(of file: URL) -> [Int] { all[file.standardizedFileURL.path] ?? [] }

	public func set(_ lines: [Int], of file: URL) {
		var files = all
		files[file.standardizedFileURL.path] = lines.isEmpty ? nil : lines
		var projects = defaults.dictionary(forKey: Self.key) ?? [:]
		projects[project] = files.isEmpty ? nil : files
		defaults.set(projects, forKey: Self.key)
	}
}
