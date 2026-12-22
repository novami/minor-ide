import Foundation

/// Languages the user chose over the file name, for one file or for every file of an extension.
/// Kept in user defaults by the language's name, empty for plain text.
nonisolated public enum LanguageChoices {
	static let fileKey = "LanguagesByFile"
	static let extensionKey = "LanguagesByExtension"

	public struct Choice: Sendable {
		/// Nil for plain text.
		public var language: SyntaxLanguage?
	}

	public static func choice(forPath path: String, defaults: UserDefaults = .standard) -> Choice? {
		let name = (defaults.dictionary(forKey: fileKey)?[path] ?? defaults.dictionary(forKey: extensionKey)?[fileExtension(path)]) as? String
		return name.map { name in Choice(language: SyntaxLanguage.all.first { $0.name == name }) }
	}

	/// For every file of the extension, or for this one only.
	public static func choose(_ language: SyntaxLanguage?, path: String, wholeExtension: Bool, defaults: UserDefaults = .standard) {
		forget(path: path, defaults: defaults)
		let key = wholeExtension ? extensionKey : fileKey
		var choices = defaults.dictionary(forKey: key) ?? [:]
		choices[wholeExtension ? fileExtension(path) : path] = language?.name ?? ""
		defaults.set(choices, forKey: key)
	}

	/// Back to the language of the file name, for the file and its extension.
	public static func forget(path: String, defaults: UserDefaults = .standard) {
		for (key, entry) in [(fileKey, path), (extensionKey, fileExtension(path))] {
			var choices = defaults.dictionary(forKey: key) ?? [:]
			if choices.removeValue(forKey: entry) != nil { defaults.set(choices, forKey: key) }
		}
	}

	public static func fileExtension(_ path: String) -> String {
		(path as NSString).pathExtension.lowercased()
	}
}
