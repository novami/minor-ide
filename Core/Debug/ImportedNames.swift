import Foundation

/// The imported names of a file as the running script calls them. Vite, webpack and the TypeScript compiler make `expect` into
/// `__vite_ssr_import_0__.expect` or `vitest_1.expect`, so an expression with the name of the source would find nothing.
nonisolated struct ImportedNames: Sendable {
	/// By name in the source.
	private(set) var names: [String: String] = [:]

	/// `script` is the running text, `source` that of the file, the one with the number `index` in the map.
	init(script: String, map: SourceMap, index: Int, source: String) {
		var imported: Set<String> = [], spaces: Set<String> = []
		for statement in source.matches(of: #/\bimport\b([^'"`;=()]*?)\bfrom\b/#) {
			let words = statement.1
			spaces.formUnion(words.matches(of: #/\*\s*as\s+([\p{L}_$][\p{L}\p{N}_$]*)/#).map { String($0.1) })
			imported.formUnion(words.matches(of: #/[\p{L}_$][\p{L}\p{N}_$]*/#).map { String($0.0) })
		}
		guard !imported.isEmpty else { return }
		let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
		// A bundle has megabytes, so byte by byte.
		let code = Array(script.utf8), dot = UInt8(ascii: "."), newline = UInt8(ascii: "\n")
		var number = 0, start = 0, at = 0
		while at < code.count {
			defer { at += 1 }
			if code[at] == newline { (number, start) = (number + 1, at + 1) }
			guard code[at] == dot, at > 0, Self.isWord(code[at - 1]) else { continue }
			var first = at, end = at + 1
			while first > start, Self.isWord(code[first - 1]) { first -= 1 }
			while end < code.count, Self.isWord(code[end]) { end += 1 }
			let object = code[first..<at]
			guard end > at + 1, object.contains(UInt8(ascii: "_")), first == start || code[first - 1] != dot else { continue }
			// Columns count UTF-16.
			let column = String(decoding: code[start..<first], as: UTF8.self).utf16.count
			guard let place = map.place(line: number, column: column), place.source == index, lines.indices.contains(place.line),
			      let name = Self.name(in: lines[place.line], at: place.column), names[name] == nil, imported.contains(name) else { continue }
			let holder = String(decoding: object, as: UTF8.self)
			if name != holder { names[name] = spaces.contains(name) ? holder : holder + "." + String(decoding: code[(at + 1)..<end], as: UTF8.self) }
		}
	}

	private static func isWord(_ byte: UInt8) -> Bool { PHPCompletion.isWord(byte) || byte == UInt8(ascii: "$") }

	private static func name(in line: Substring, at column: Int) -> String? {
		guard let start = line.utf16.index(line.startIndex, offsetBy: column, limitedBy: line.endIndex), let match = line[start...].prefixMatch(of: #/[\p{L}_$][\p{L}\p{N}_$]*/#) else { return nil }
		return String(match.0)
	}

	/// What finds the value of a name: a variable nearer than the import goes first, a global object of the same name does not.
	/// Not for a watch, as reading a global object may count as a change.
	static func finder(_ name: String, _ running: String) -> String {
		"(() => { try { if (\(name) !== globalThis.\(name) || \(name) === undefined) return \(name) } catch {} return \(running) })()"
	}

	/// The expression for the running script. `nearer` are the variables between it and the imports, nil when they are not known
	/// yet, as for the condition of a breakpoint.
	func applied(to expression: String, nearer: Set<String>? = nil) -> String {
		// An arrow function may call its parameters the same.
		let parameters = Set(expression.matches(of: #/(\([^()]*\)|[\w$]+)\s*=>/#).flatMap { $0.1.matches(of: #/[\w$]+/#).map { String($0.0) } })
		let used = names.filter { expression.contains($0.key) && !parameters.contains($0.key) && nearer?.contains($0.key) != true }
		guard !used.isEmpty else { return expression }
		let bytes = Array(expression.utf8), code = JSTests.masked(bytes)
		var result: [UInt8] = [], at = 0
		while at < bytes.count {
			var end = at
			while end < bytes.count, Self.isWord(code[end]) { end += 1 }
			guard end > at else {
				result.append(bytes[at])
				at += 1
				continue
			}
			let word = bytes[at..<end], before = code[..<at].last { !$0.isASCIISpace }, after = code[end...].first { !$0.isASCIISpace }
			let isSpread = code[..<at].suffix(3) == [0x2E, 0x2E, 0x2E]
			let isKey = after == UInt8(ascii: ":") && (before == UInt8(ascii: "{") || before == UInt8(ascii: ","))
			let name = String(decoding: word, as: UTF8.self)
			if let running = used[name], before != UInt8(ascii: ".") || isSpread, !isKey {
				// Called without the object that holds it, as the script does.
				result += Array((nearer == nil ? Self.finder(name, running) : running.contains(".") ? "(0,\(running))" : running).utf8)
			} else {
				result += word
			}
			at = end
		}
		return String(decoding: result, as: UTF8.self)
	}
}
