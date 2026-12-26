import Foundation

/// How Nette makes a class from the name of a presenter, `App\UI\Admin\Product\ProductPresenter` from `Admin:Product`, by `mapping`
/// of `application` in NEON.
nonisolated struct PresenterMapping: Sendable {
	private struct Mask: Sendable {
		let lead: String
		let module: String
		let presenter: String

		/// `App\*Module\Presenters\*Presenter`, nil for one that Nette refuses.
		init?(_ text: String) {
			guard let match = text.wholeMatch(of: /\\?([\w\\]*\\)?(\w*\*\w*?\\)?([\w\\]*\*\*?\w*)/) else { return nil }
			(lead, module, presenter) = (match.1.map(String.init) ?? "", match.2.map(String.init) ?? "*Module\\", String(match.3))
		}

		/// `[App\UI, *, **Presenter]`
		init(_ lead: String, _ module: String, _ presenter: String) {
			(self.lead, self.module, self.presenter) = (lead.isEmpty ? "" : lead + "\\", module + "\\", presenter)
		}
	}

	/// What Nette has without settings, since version 3.3 and before it. A class tells which one it is.
	private static let defaults = [Mask("App\\Presentation", "*", "**Presenter"), Mask("", "*Module", "*Presenter")]

	private var masks: [String: Mask] = [:]
	/// Those for `*`.
	private var general: [Mask] { masks["*"].map { [$0] } ?? Self.defaults }

	/// Nil when the settings are in PHP, which is not read.
	init?(_ navigation: LatteNavigation) {
		let own = navigation.files.sorted()
		if own.contains(where: { $0.hasSuffix(".php") && navigation.read($0).map { PHPUsages.contains($0, Array("->setMapping(".utf8)) } == true }) { return nil }
		self.init(neon: own.filter(PHPReading.isNEON).compactMap(navigation.read))
	}

	/// Settings of the files one after another.
	init(neon sources: [[UInt8]]) {
		for source in sources where PHPUsages.contains(source, Array("mapping".utf8)) {
			let tokens = NEONParser.tokens(of: source)
			guard let start = tokens.indices.first(where: { tokens[$0].indent?.isEmpty == true && NetteServices.text(tokens[$0], source) == "application" && $0 + 1 < tokens.count && NetteServices.isChar(tokens[$0 + 1], ":") }) else { continue }
			for (key, value) in NetteServices.pairs(tokens[(start + 2)...], source) where key == "mapping" {
				let modules = NetteServices.pairs(value, source)
				for (module, value) in modules.isEmpty ? [("*", value)] : modules {
					let texts = value.filter { [.literal, .string].contains($0.kind) }.map { NetteServices.text($0, source) }
					if texts.count == 1 { masks[module] = Mask(texts[0]) ?? masks[module] }
					if texts.count == 3 { masks[module] = Mask(texts[0], texts[1], texts[2]) }
				}
			}
		}
	}

	/// The class of `Admin:Product`, or more of them without settings.
	func types(of name: String) -> [String] { general.compactMap { type(of: name, $0) } }

	private func type(of name: String, _ general: Mask) -> String? {
		var parts = name.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
		guard let first = parts.first, !parts.contains("") else { return nil }
		var mask = general
		if parts.count > 1, let own = masks[first] {
			mask = own
			parts.removeFirst()
		}
		guard let last = parts.popLast() else { return nil }
		return mask.lead + parts.map { Self.filled(mask.module, $0) }.joined() + Self.filled(mask.presenter, last)
	}

	/// `Admin:Product` for its class, nil when Nette does not find the class so.
	func name(of type: String) -> String? {
		let all = masks.filter { $0.key != "*" }.map { ($0.key, $0.value) } + general.map { ("*", $0) }
		for (module, mask) in all.sorted(by: { ($0.1.lead.count, $0.0) > ($1.1.lead.count, $1.0) }) where type.hasPrefix(mask.lead) {
			guard let parts = Self.parts(type.dropFirst(mask.lead.count), mask) else { continue }
			let name = ((module == "*" ? [] : [module]) + parts).joined(separator: ":")
			if types(of: name).contains(type) { return name }
		}
		return nil
	}

	/// Whether Nette finds the presenter `App\UI\Product\ProductPresenter` only while its namespace ends with its name, as `**` asks for.
	func needsNamespace(_ type: String) -> Bool {
		var parts = type.split(separator: "\\").map(String.init)
		guard let name = name(of: type), let short = parts.popLast().flatMap(LattePresenter.name), parts.last == short else { return false }
		// Any other name tells it.
		let other = short + "X", start = parts.dropLast().map { $0 + "\\" }.joined()
		return self.name(of: start + short + "\\" + other + "Presenter") == nil && self.name(of: start + other + "\\" + other + "Presenter") == name.dropLast(short.count) + other
	}

	/// `Admin` of `Admin:Product`, empty without a module.
	static func module(of name: String) -> String { name.lastIndex(of: ":").map { String(name[..<$0]) } ?? "" }

	private static func filled(_ mask: String, _ part: String) -> String {
		mask.replacing("**", with: part + "\\" + part).replacing("*", with: part)
	}

	private static func parts(_ rest: Substring, _ mask: Mask) -> [String]? {
		// What stands for a star has no `\`, so there are only as many ways as parts.
		for part in starts(rest, mask.presenter) where filled(mask.presenter, part) == rest { return [part] }
		for part in starts(rest, mask.module) {
			let text = filled(mask.module, part)
			if rest.hasPrefix(text), let others = parts(rest.dropFirst(text.count), mask) { return [part] + others }
		}
		return nil
	}

	/// What the first star may stand for.
	private static func starts(_ rest: Substring, _ mask: String) -> [String] {
		let lead = mask.prefix { $0 != "*" }
		guard rest.hasPrefix(lead) else { return [] }
		let text = rest.dropFirst(lead.count).prefix { $0 != "\\" }, tail = mask.dropFirst(lead.count).drop { $0 == "*" }.prefix { $0 != "\\" }
		return Array(Set([String(text), text.hasSuffix(tail) ? String(text.dropLast(tail.count)) : ""])).filter { !$0.isEmpty }.sorted { $0.count < $1.count }
	}
}
