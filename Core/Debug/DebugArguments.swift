import Foundation

/// The arguments a program is debugged with, per folder, in the app's preferences.
nonisolated public struct DebugArguments {
	private static let key = "DebugArguments"
	private let defaults: UserDefaults

	public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

	/// As typed.
	public func text(of directory: URL) -> String {
		defaults.dictionary(forKey: Self.key)?[directory.standardizedFileURL.path] as? String ?? ""
	}

	public func set(_ text: String, of directory: URL) {
		var folders = defaults.dictionary(forKey: Self.key) ?? [:]
		folders[directory.standardizedFileURL.path] = text.isEmpty ? nil : text
		defaults.set(folders, forKey: Self.key)
	}

	/// The words of a line, with quotes and backslashes as in a shell and nothing expanded;
	/// nil where a quote or a backslash is left open.
	public static func split(_ text: String) -> [String]? {
		var words: [String] = []
		var word: String?
		var quote: Character?
		var escaped = false
		for character in text {
			if escaped {
				// Inside double quotes a backslash only takes a quote or a backslash.
				if quote == "\"", character != "\"", character != "\\" { word = (word ?? "") + "\\" }
				word = (word ?? "") + String(character)
				escaped = false
			} else if character == "\\", quote != "'" {
				escaped = true
			} else if let open = quote {
				if character == open { quote = nil } else { word = (word ?? "") + String(character) }
			} else if character == "\"" || character == "'" {
				quote = character
				word = word ?? ""
			} else if character.isWhitespace {
				if let found = word { words.append(found) }
				word = nil
			} else {
				word = (word ?? "") + String(character)
			}
		}
		guard quote == nil, !escaped else { return nil }
		if let found = word { words.append(found) }
		return words
	}
}
