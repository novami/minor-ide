import Foundation

/// Contents of settings.json (user: ~/Library/Application Support/MinorIDE/settings.json,
/// project: <root>/.minoride/settings.json). Example:
///
///     {
///       "detect_indent": true,
///       "format": {
///         "*":   { "end_of_line": "lf" },
///         "php": { "preset": "nette" },
///         "go":  { "tab_width": 8 }
///       }
///     }
nonisolated public struct SettingsFile: Sendable, Equatable {
	/// Section ("*" or a language id) → EditorConfig-style properties, plus "preset".
	public var format: [String: [String: String]] = [:]
	public var detectIndent: Bool?
	/// Save edited files when their window or the app loses focus (off unless set).
	public var autoSave: Bool?
	/// Soft wrap long lines in every editor (off unless set).
	public var wrapLines: Bool?
	/// Names of parameters and types shown between the code (on unless set).
	public var inlayHints: Bool?
	/// Git blame column left of the line numbers (off unless set).
	public var blameColumn: Bool?
	/// What the blame column shows of the author: "name", "email" or "both" (name unless set).
	public var blameAuthor: String?
	/// Editor font family and size (system monospaced, 13 unless set).
	public var fontFamily: String?
	public var fontSize: Double?
	/// Colours of code: "muted", "vivid" or "blue_sand" (muted unless set).
	public var colorTheme: String?
	/// UI language as a locale code ("cs-CZ"), nil or "system" follows the system. Applies after a restart.
	public var language: String?
	/// The port Xdebug connects to (9003, the Xdebug 3 default, unless set).
	public var xdebugPort: Int?
	/// Megabytes that Local History may take on the disk (1 GB unless set).
	public var localHistoryLimit: Int?
	/// The user's code templates, a repeated or incomplete entry is skipped by who uses it.
	public var templates: [CodeTemplate] = []

	public init() {}

	public init(json data: Data) throws {
		let value = try JSONDecoder().decode(JSONValue.self, from: data)
		if case .bool(let b)? = value["detect_indent"] { detectIndent = b }
		if case .bool(let b)? = value["auto_save"] { autoSave = b }
		if case .bool(let b)? = value["wrap_lines"] { wrapLines = b }
		if case .bool(let b)? = value["inlay_hints"] { inlayHints = b }
		if case .bool(let b)? = value["blame_column"] { blameColumn = b }
		if case .string(let a)? = value["blame_author"] { blameAuthor = a }
		if case .string(let f)? = value["font_family"], !f.isEmpty { fontFamily = f }
		if case .number(let n)? = value["font_size"], n > 0 { fontSize = n }
		if case .string(let c)? = value["color_theme"] { colorTheme = c }
		if case .string(let l)? = value["language"], !l.isEmpty { language = l }
		if case .number(let n)? = value["xdebug_port"], n >= 1024, n <= 65_535 { xdebugPort = Int(n) }
		if case .number(let n)? = value["local_history_limit"], n >= 10, n <= 1_000_000 { localHistoryLimit = Int(n) }
		templates = value["templates"]?.arrayValue?.compactMap(CodeTemplate.init) ?? []
		if case .object(let sections)? = value["format"] {
			for (section, props) in sections {
				guard case .object(let p) = props else { continue }
				format[section] = p.compactMapValues { v in
					switch v {
					case .string(let s): s
					// `Int(n)` would crash on a number out of range.
					case .number(let n): Int(exactly: n).map(String.init) ?? "\(n)"
					case .bool(let b): b ? "true" : "false"
					default: nil
					}
				}
			}
		}
	}

	public static func load(_ url: URL) -> SettingsFile? {
		// A project's file may be hostile: only a regular file of a sensible size.
		guard let data = BoundedRead.data(url) else { return nil }
		return try? SettingsFile(json: data)
	}

	/// Written when the user opens settings for the first time.
	public static let template = """
	{
	  "detect_indent": true,
	  "blame_author": "name",
	  "format": {
	    "*": {
	      "end_of_line": "lf",
	      "charset": "utf-8",
	      "insert_final_newline": true,
	      "trim_trailing_whitespace": "modified"
	    },
	    "php": { "preset": "psr12" },
	    "go": { "tab_width": 4 },
	    "javascript": { "indent_size": 2 }
	  }
	}

	"""

	public enum UpdateError: Error { case unreadable }

	/// settings.json `data` with one value changed and everything else kept (keys come out
	/// sorted). `section` nil is a top-level key, otherwise a section of "format", nil `value`
	/// removes the key and a section left empty. A file that is not a JSON object is not
	/// overwritten (throws).
	public static func updating(_ data: Data?, section: String?, key: String, value: JSONValue?) throws -> Data {
		var root: [String: JSONValue] = [:]
		if let data, !data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) {
			guard case .object(let object)? = try? JSONDecoder().decode(JSONValue.self, from: data) else { throw UpdateError.unreadable }
			root = object
		}
		if let section {
			guard case .object(var format) = root["format"] ?? .object([:]) else { throw UpdateError.unreadable }
			guard case .object(var props) = format[section] ?? .object([:]) else { throw UpdateError.unreadable }
			props[key] = value
			format[section] = props.isEmpty ? nil : .object(props)
			root["format"] = format.isEmpty ? nil : .object(format)
		} else {
			root[key] = value
		}
		let encoder = JSONEncoder()
		encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
		return try encoder.encode(JSONValue.object(root)) + Data("\n".utf8)
	}

	public static var userURL: URL {
		AppData.folder.appendingPathComponent("settings.json")
	}
}

/// Where each effective value came from, for the status bar and debugging.
nonisolated public enum FormatSource: String, Sendable {
	case defaults, user, project, editorConfig, detected, file
}

nonisolated public struct ResolvedFormat: Sendable {
	public var settings: FormatSettings
	public var indentSource: FormatSource
	public var lineEndingSource: FormatSource
}

/// Precedence, lowest to highest: language defaults (PSR-12, gofmt, …) < user settings <
/// project settings < .editorconfig. These are for new files: an existing file keeps its own line
/// ending and, unless detection is turned off, its own indentation.
nonisolated public enum FormatResolver {
	public static func resolve(
		path: String,
		user: SettingsFile?,
		project: SettingsFile?,
		editorConfig: [String: String],
		detected: DetectedFormat?
	) -> ResolvedFormat {
		let language = Language.id(forFile: path)
		let fileName = (path as NSString).lastPathComponent
		let preset = project?.format[language]?["preset"] ?? user?.format[language]?["preset"]

		var s = FormatSettings()
		var indentSource = FormatSource.defaults
		var eolSource = FormatSource.defaults
		func layer(_ props: [String: String]?, _ source: FormatSource) {
			guard let props, !props.isEmpty else { return }
			s.apply(props)
			if props["indent_style"] != nil || props["indent_size"] != nil { indentSource = source }
			if props["end_of_line"] != nil { eolSource = source }
		}
		s.apply(FormatDefaults.properties(language: language, fileName: fileName, preset: preset))
		layer(user?.format["*"], .user)
		layer(user?.format[language], .user)
		layer(project?.format["*"], .project)
		layer(project?.format[language], .project)
		layer(editorConfig, .editorConfig)

		if let detected {
			if let eol = detected.lineEnding {
				s.lineEnding = eol
				eolSource = .file
			}
			let detect = project?.detectIndent ?? user?.detectIndent ?? true
			if detect, let style = detected.indentStyle {
				s.indentStyle = style
				if let size = detected.indentSize { s.indentSize = size }
				indentSource = .detected
			}
		}
		return ResolvedFormat(settings: s, indentSource: indentSource, lineEndingSource: eolSource)
	}
}
