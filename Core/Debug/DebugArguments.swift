import Foundation

/// The arguments a program is debugged with, per folder, in the app's preferences. A line
/// that seems to hold a secret is not written there: it lasts until the app quits.
@MainActor
public struct DebugArguments {
	private static let key = "DebugArguments"
	private static var unsaved: [String: String] = [:]
	private let defaults: UserDefaults

	public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

	/// As typed.
	public func text(of directory: URL) -> String {
		let path = directory.standardizedFileURL.path
		return Self.unsaved[path] ?? defaults.dictionary(forKey: Self.key)?[path] as? String ?? ""
	}

	public func set(_ text: String, of directory: URL) {
		let path = directory.standardizedFileURL.path
		let words = Self.split(text) ?? []
		let isSecret = Self.masked(words) != words
		Self.unsaved[path] = isSecret ? text : nil
		var folders = defaults.dictionary(forKey: Self.key) ?? [:]
		folders[path] = text.isEmpty || isSecret ? nil : text
		defaults.set(folders, forKey: Self.key)
	}

	/// The words with whatever seems secret replaced: the value of an option or variable
	/// named like one, and the password in an address.
	public nonisolated static func masked(_ words: [String]) -> [String] {
		let secret = /(?i)passw|passphrase|pwd|secret|token|api[-_]?key|private[-_]?key|credential|auth/
		var result: [String] = []
		var hidesNext = false
		for word in words {
			if hidesNext, !word.hasPrefix("-") {
				result.append("•••")
				hidesNext = false
				continue
			}
			hidesNext = false
			if let match = word.firstMatch(of: /^([^=]*)=(.+)$/), match.1.contains(secret) {
				result.append("\(match.1)=•••")
			} else if word.hasPrefix("-"), !word.contains("="), word.contains(secret) {
				result.append(word)
				hidesNext = true
			} else {
				result.append(word.replacing(/(:\/\/[^\/\s:@]*:)[^\/\s@]+@/) { "\($0.1)•••@" })
			}
		}
		return result
	}

	/// The words of a line, with quotes and backslashes as in a shell and nothing expanded;
	/// nil where a quote or a backslash is left open.
	public nonisolated static func split(_ text: String) -> [String]? {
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
