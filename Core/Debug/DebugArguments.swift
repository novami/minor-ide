import Foundation

/// The arguments a program or tests are debugged with, per folder, in the app's preferences.
/// A private line (the user's choice, or one that seems to hold a secret) is not written
/// there: it lasts until the app quits.
@MainActor
public struct DebugArguments {
	private static let key = "DebugArguments"
	private static var unsaved: [String: String] = [:]
	private let defaults: UserDefaults

	public init(defaults: UserDefaults = .standard) { self.defaults = defaults }

	/// As typed.
	public func text(of directory: URL, mode: DebugTarget.Mode = .program) -> String {
		let key = Self.key(directory, mode)
		return Self.unsaved[key] ?? defaults.dictionary(forKey: Self.key)?[key] as? String ?? ""
	}

	public func isPrivate(_ directory: URL, mode: DebugTarget.Mode = .program) -> Bool {
		Self.unsaved[Self.key(directory, mode)] != nil
	}

	public func set(_ text: String, of directory: URL, mode: DebugTarget.Mode = .program, remember: Bool = true) {
		let key = Self.key(directory, mode), words = Self.split(text) ?? []
		let isPrivate = !text.isEmpty && (!remember || Self.masked(words) != words)
		Self.unsaved[key] = isPrivate ? text : nil
		var folders = defaults.dictionary(forKey: Self.key) ?? [:]
		folders[key] = text.isEmpty || isPrivate ? nil : text
		defaults.set(folders, forKey: Self.key)
	}

	private static func key(_ directory: URL, _ mode: DebugTarget.Mode) -> String {
		(mode == .tests ? "tests:" : "") + directory.standardizedFileURL.path
	}

	/// What the tests' dialog starts with: the remembered line, unless the caret stands in a
	/// test that line does not select (or narrow down).
	public nonisolated static func testLine(remembered: String, pattern: String?) -> String {
		guard let pattern else { return remembered }
		let selects = split(remembered)?.contains { $0.hasSuffix(pattern) || $0.contains(pattern + "/") } ?? false
		return selects ? remembered : "-test.run \(quoted(pattern)) -test.v"
	}

	/// A word as `split` reads it back.
	public nonisolated static func quoted(_ word: String) -> String {
		if !word.contains("'") { return "'\(word)'" }
		return "\"" + word.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
	}

	private nonisolated static var secretName: Regex<Substring> {
		/(?i)passw|passphrase|pwd|secret|token|api[-_]?key|private[-_]?key|credential|auth|(?:^|[^a-z])pass(?![a-z])/
	}

	/// An expression comparing something named like a secret with a literal, or holding an
	/// address with a password.
	public nonisolated static func isSecret(expression: String) -> Bool {
		expression.contains(secretName) && expression.contains(/["`']/)
			|| expression.contains(/:\/\/[^\/\s:@]*:[^\/\s@]+@/)
	}

	/// Whether an environment variable seems to hold a secret, by its name or as an address with
	/// a password.
	public nonisolated static func isSecret(variable: String, value: String) -> Bool {
		variable.contains(secretName) || masked([value]) != [value]
	}

	/// The words with whatever seems secret replaced: the value of an option or variable
	/// named like one, and the password in an address.
	public nonisolated static func masked(_ words: [String]) -> [String] {
		let secret = secretName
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

	/// The words of a line, with quotes and backslashes as in a shell and nothing expanded.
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
