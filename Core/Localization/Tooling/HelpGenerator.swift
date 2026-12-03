// Used by Tools/l10n.sh and the tests, not part of released builds.
#if DEBUG
import Foundation

/// Builds the Help book of every language from one source: the page skeletons `Pages/<page>.html` with
/// `{{key}}` placeholders and one text file per language `Texts/<locale>.json` (same format as the app texts).
/// A text may hold the inline markup `<b>`, `<i>`, `<code>` and `<a href>`, it must match the English one.
nonisolated public struct HelpGenerator {
	public let sources: URL
	public let required: Set<String>
	/// English texts that stay English in every language (`keepEnglish` of en-US.json).
	public let keptLabels: Set<String>
	public let sourceLanguage = "en-US"

	public init(sources: URL, required: Set<String>, keptLabels: Set<String>) {
		self.sources = sources
		self.required = required
		self.keptLabels = keptLabels
	}

	/// The kept texts of the app strings, without a trailing ellipsis.
	public static func keptLabels(of source: Catalog) -> Set<String> {
		var out = Set<String>()
		for (key, message) in source.messages where source.meta.keepsEnglish(key) {
			guard let template = message.text ?? message.plural[.other], !template.segments.isEmpty else { continue }
			guard case .literal(let text)? = template.segments.first, template.segments.count == 1 else { continue }
			out.insert(text.replacingOccurrences(of: "…", with: ""))
		}
		return out
	}

	public struct Output {
		/// Relative path in the Help book (`cs.lproj/find.html`) and its content.
		public var files: [String: String] = [:]
		public var report = Validator.Report()
	}

	/// The `.lproj` name of a language: the language code, the whole locale when two share the code.
	public static func lproj(of locale: String, among locales: [String]) -> String {
		let language = String(locale.split(separator: "-").first ?? "")
		return locales.filter { $0.split(separator: "-").first.map(String.init) == language }.count > 1 ? locale : language
	}

	public func run() -> Output {
		var out = Output()
		let fm = FileManager.default
		let pageFiles = ((try? fm.contentsOfDirectory(at: sources.appendingPathComponent("Pages"), includingPropertiesForKeys: nil)) ?? [])
			.filter { $0.pathExtension == "html" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
		let textFiles = ((try? fm.contentsOfDirectory(at: sources.appendingPathComponent("Texts"), includingPropertiesForKeys: nil)) ?? [])
			.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
		var pages: [(name: String, skeleton: String)] = []
		for url in pageFiles {
			guard let text = try? String(contentsOf: url, encoding: .utf8) else { out.report.errors.append("\(url.lastPathComponent): cannot be read"); continue }
			pages.append((url.deletingPathExtension().lastPathComponent, text))
		}
		guard let sourceURL = textFiles.first(where: { $0.lastPathComponent == sourceLanguage + ".json" }),
		      let (_, source) = Validator.read(sourceURL, into: &out.report) else {
			out.report.errors.append("Texts/\(sourceLanguage).json is missing or invalid")
			return out
		}
		var catalogs: [(locale: String, catalog: Catalog)] = [(sourceLanguage, source)]
		for url in textFiles where url != sourceURL {
			if let (_, catalog) = Validator.read(url, into: &out.report) { catalogs.append((catalog.meta.locale, catalog)) }
		}
		for language in required where !catalogs.contains(where: { $0.locale == language }) {
			out.report.errors.append("Texts/\(language).json is required but missing")
		}

		// The skeletons use exactly the English keys.
		var used = Set<String>()
		for page in pages {
			for key in Self.placeholders(in: page.skeleton) where key != "lang" {
				used.insert(key)
				if source.messages[key] == nil { out.report.errors.append("Pages/\(page.name).html: {{\(key)}} is not in Texts/en-US.json") }
			}
		}
		for key in source.messages.keys.sorted() where !used.contains(key) {
			out.report.errors.append("Texts/en-US.json: \(key) is not used in any page")
		}

		let locales = catalogs.map(\.locale)
		for (locale, catalog) in catalogs {
			let file = "Texts/\(locale).json"
			var done = 0
			if locale != sourceLanguage {
				for key in catalog.messages.keys.sorted() where source.messages[key] == nil { out.report.errors.append("\(file): \(key) is not in en-US.json") }
				for key in source.messages.keys.sorted() {
					guard let message = catalog.messages[key] else {
						if required.contains(locale) { out.report.errors.append("\(file): \(key) is not translated") }
						else { out.report.warnings.append("\(file): \(key) is not translated") }
						continue
					}
					if let problem = check(Self.text(message), against: Self.text(source.messages[key])) {
						out.report.errors.append("\(file):\(message.line): \(key): \(problem)")
					} else { done += 1 }
				}
				out.report.completeness.append(("help \(locale)", done, source.messages.count))
			}
			// The book: a missing text falls back to English.
			let folder = Self.lproj(of: locale, among: locales) + ".lproj"
			for page in pages {
				out.files["\(folder)/\(page.name).html"] = Self.render(page.skeleton, lang: Self.lproj(of: locale, among: locales)) { key in
					catalog.messages[key].map(Self.text) ?? Self.text(source.messages[key])
				}
			}
			let title = catalog.messages["index.appleTitle"].map(Self.text) ?? Self.text(source.messages["index.appleTitle"])
			out.files["\(folder)/InfoPlist.strings"] = "\"HPDBookTitle\" = \"\(title.replacingOccurrences(of: "\"", with: "\\\""))\";\n"
		}
		return out
	}

	private static func text(_ message: Message?) -> String {
		guard let template = message?.text else { return "" }
		return template.segments.map { if case .literal(let s) = $0 { s } else { "" } }.joined()
	}

	static func placeholders(in skeleton: String) -> [String] {
		skeleton.matches(of: /\{\{([A-Za-z0-9_.]+)\}\}/).map { String($0.output.1) }
	}

	static func render(_ skeleton: String, lang: String, text: (String) -> String) -> String {
		var result = skeleton
		for key in Set(placeholders(in: skeleton)) {
			result = result.replacingOccurrences(of: "{{\(key)}}", with: key == "lang" ? lang : text(key))
		}
		return result
	}

	/// Markup and entities of a translation equal the English ones, kept labels stay English.
	private func check(_ translation: String, against english: String) -> String? {
		if translation.isEmpty { return "is empty" }
		let tags = { (s: String) in s.matches(of: /<[^>]+>/).map { String($0.output) } }
		if tags(translation) != tags(english) { return "the markup must match the English text" }
		for bold in english.matches(of: /<b>([^<]*)<\/b>/) {
			for part in bold.output.1.split(separator: "›").map({ $0.replacingOccurrences(of: "…", with: "").trimmingCharacters(in: .whitespaces) })
			where keptLabels.contains(part) && !translation.contains(part) {
				return "\"\(part)\" stays English (keepEnglish in en-US.json)"
			}
		}
		return nil
	}
}
#endif
