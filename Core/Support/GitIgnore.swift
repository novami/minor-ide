import Foundation

/// Patterns of one `.gitignore` file (or `.git/info/exclude`), matched against paths relative
/// to the folder of the file. Supports `#` comments, `!` negation, `\` escapes, trailing `/`
/// (folders only), anchoring by a `/` at the start or in the middle, `*`, `?`, `[…]` and `**`.
nonisolated public struct GitIgnore: Sendable {
	struct Rule: Sendable {
		let pattern: Glob
		let negate: Bool
		let dirOnly: Bool
		/// Contains a slash: matched against the whole relative path, else against the name.
		let anchored: Bool
	}

	let rules: [Rule]

	/// Rules read from one file and from all files of a tree: a hostile repository could hold
	/// hundreds of thousands in each of many folders.
	static let maxRulesPerFile = 10_000
	static let maxRulesPerTree = 100_000

	public init(_ text: String) {
		var rules: [Rule] = []
		for raw in text.split(omittingEmptySubsequences: true, whereSeparator: { $0 == "\n" || $0 == "\r" }) {
			var line = Array(raw.utf8)
			if rules.count >= Self.maxRulesPerFile { break }
			guard let first = line.first, first != UInt8(ascii: "#") else { continue }
			// Trailing spaces are dropped unless escaped.
			while line.last == 0x20, !(line.count >= 2 && line[line.count - 2] == UInt8(ascii: "\\")) { line.removeLast() }
			var negate = false
			if line.first == UInt8(ascii: "!") { negate = true; line.removeFirst() }
			else if line.first == UInt8(ascii: "\\") { line.removeFirst() }
			var dirOnly = false
			if line.last == UInt8(ascii: "/") { dirOnly = true; line.removeLast() }
			guard !line.isEmpty else { continue }
			let anchored = line.contains(UInt8(ascii: "/"))
			if line.first == UInt8(ascii: "/") { line.removeFirst() }
			rules.append(Rule(pattern: Glob(String(decoding: line, as: UTF8.self)), negate: negate, dirOnly: dirOnly, anchored: anchored))
		}
		self.rules = rules
	}

	public var isEmpty: Bool { rules.isEmpty }

	/// true = ignored, false = explicitly not ignored (`!`), nil = no pattern matches.
	public func match(_ relativePath: String, isDirectory: Bool) -> Bool? {
		// Most folders have no patterns, and a walk asks for every path in each of them.
		guard !rules.isEmpty else { return nil }
		let path = Array(relativePath.unicodeScalars)[...]
		let name = path.lastIndex(of: "/").map { path[($0 + 1)...] } ?? path
		for rule in rules.reversed() {
			if rule.dirOnly && !isDirectory { continue }
			if rule.pattern.matches(rule.anchored ? path : name) { return !rule.negate }
		}
		return nil
	}
}

/// The `.gitignore` files of a tree, read on demand and cached per folder. Deeper files win
/// over higher ones. `.git/info/exclude` of the root is the lowest priority.
nonisolated public final class GitIgnoreSet: @unchecked Sendable {
	public let root: URL
	private let lock = NSLock()
	private var files: [String: GitIgnore] = [:] // folder relative path ("" = root) → patterns
	private let exclude: GitIgnore?
	private var ruleTotal = 0

	public init(root: URL) {
		self.root = root.standardizedFileURL
		let info = GitHead.gitDirectory(for: self.root).map { $0.appendingPathComponent("info/exclude") }
		exclude = info.flatMap { BoundedRead.text($0) }.map(GitIgnore.init)
	}

	/// Forgets cached files (a `.gitignore` changed).
	public func reset() { lock.withLock { files = [:]; ruleTotal = 0 } }

	private func patterns(in folder: String) -> GitIgnore {
		if let known = lock.withLock({ files[folder] }) { return known }
		let url = folder.isEmpty ? root : root.appendingPathComponent(folder)
		let text = BoundedRead.text(url.appendingPathComponent(".gitignore")) ?? ""
		// Past the budget of the whole tree further files count as empty.
		let parsed = lock.withLock { ruleTotal } >= GitIgnore.maxRulesPerTree ? GitIgnore("") : GitIgnore(text)
		lock.withLock {
			ruleTotal += parsed.rules.count
			files[folder] = parsed
		}
		return parsed
	}

	/// Whether `path` itself matches, ignoring its parents (the walk stops at ignored folders).
	public func matches(_ path: String, isDirectory: Bool) -> Bool {
		var folder = path
		while true {
			let cut = folder.lastIndex(of: "/")
			folder = cut.map { String(folder[..<$0]) } ?? ""
			let rel = folder.isEmpty ? path : String(path.dropFirst(folder.count + 1))
			if let result = patterns(in: folder).match(rel, isDirectory: isDirectory) { return result }
			if folder.isEmpty { break }
		}
		return exclude?.match(path, isDirectory: isDirectory) ?? false
	}

	/// Whether `path` or one of its folders is ignored.
	public func isIgnored(_ path: String, isDirectory: Bool) -> Bool {
		let parts = path.split(separator: "/")
		var prefix = ""
		for (i, part) in parts.enumerated() {
			prefix = prefix.isEmpty ? String(part) : prefix + "/" + part
			let last = i == parts.count - 1
			if matches(prefix, isDirectory: last ? isDirectory : true) { return true }
		}
		return false
	}
}
