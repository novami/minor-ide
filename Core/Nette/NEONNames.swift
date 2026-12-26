/// The class names of a NEON file: `App\Model\Users`, `@App\Mailer`, `App\Router::create`.
/// Names inside longer text, double-quoted strings and service names are not among them.
nonisolated struct NEONNames {
	struct Reference: Equatable {
		/// Bytes of the name and its `::member` as written, without `@` and quotes.
		let range: Range<Int>
		/// Fully qualified, without a leading `\`.
		let type: String
		let member: String?
		/// Parameters hold arbitrary text, which may only look like a class.
		let inParameters: Bool
		let quoted: Bool
	}

	private(set) var references: [Reference] = []
	/// Names called without a class, as in `setup: [setLogger(…)]`.
	private var calls: [(name: String, range: Range<Int>)] = []
	/// Single words that may or may not name a class of the global namespace.
	private var words: [(name: String, range: Range<Int>)] = []

	init(source: [UInt8]) {
		var section = ""
		let tokens = NEONParser.tokens(of: source)
		for (i, token) in tokens.enumerated() where token.kind == .literal || token.kind == .string {
			let next = i + 1 < tokens.count ? tokens[i + 1].kind : .newline
			if token.indent?.isEmpty == true, next == .char(UInt8(ascii: ":")) {
				section = String(decoding: source[token.range], as: UTF8.self)
			}
			var range = token.range
			let quoted = token.kind == .string
			if quoted {
				guard source[range.lowerBound] == UInt8(ascii: "'"), range.count > 2 else { continue }
				range = range.dropFirst().dropLast()
			}
			let service = source[range].first == UInt8(ascii: "@")
			if service { range = range.dropFirst() }
			let written = String(decoding: source[range], as: UTF8.self)
			let parts = written.components(separatedBy: "::")
			guard parts.count <= 2, parts.count == 1 || Self.isIdentifier(parts[1]) else { continue }
			var names = parts[0].split(separator: "\\", omittingEmptySubsequences: false)
			let rooted = names.first?.isEmpty == true
			if rooted { names.removeFirst() }
			guard !names.isEmpty, names.allSatisfy({ Self.isIdentifier($0) }) else { continue }
			let called = next == .char(UInt8(ascii: "("))
			// A single word is a class only where nothing else is written like this.
			let certain = names.count > 1 || rooted
				|| !service && (parts.count == 2 || called && !quoted && names[0].first?.isUppercase == true)
			guard certain else {
				if called { calls.append((written, range)) }
				words.append((written, range))
				continue
			}
			references.append(Reference(range: range, type: names.joined(separator: "\\"),
			                            member: parts.count == 2 ? parts[1] : nil,
			                            inParameters: section == "parameters", quoted: quoted))
		}
	}

	/// The places that may mean the method `name` without saying of which class.
	func calls(of name: String) -> [Range<Int32>] {
		Self.places(of: name, in: calls)
	}

	/// The single words that may mean the global class `name`.
	func words(matching name: String) -> [Range<Int32>] {
		Self.places(of: name, in: words)
	}

	private static func places(of name: String, in written: [(name: String, range: Range<Int>)]) -> [Range<Int32>] {
		written.filter { $0.name.lowercased() == name.lowercased() }.map { Int32($0.range.lowerBound)..<Int32($0.range.upperBound) }
	}

	private static func isIdentifier(_ text: some StringProtocol) -> Bool {
		guard let first = text.unicodeScalars.first, !("0"..."9").contains(first) else { return false }
		return text.unicodeScalars.allSatisfy { $0 == "_" || !$0.isASCII || $0.properties.isAlphabetic || ("0"..."9").contains($0) }
	}
}

/// A file as the PHP tools read it: PHP as it is, the class names of a NEON file and the
/// PHP of a Latte template written as PHP statements, so that names there resolve like
/// names in code.
nonisolated struct PHPReading {
	/// A name copied from the NEON file into the statements.
	private struct Segment {
		let php: Int
		let range: Range<Int>
	}

	let source: [UInt8]
	/// Of a NEON file.
	let names: NEONNames?
	/// Of a Latte template.
	let latte: LatteCode?
	private var segments: [Segment] = []

	static func isNEON(_ path: String) -> Bool { path.lowercased().hasSuffix(".neon") }

	static func isLatte(_ path: String) -> Bool { path.lowercased().hasSuffix(".latte") }

	var isPHP: Bool { names == nil && latte == nil }

	init(_ path: String, _ text: [UInt8], index: PHPIndex) {
		guard Self.isNEON(path) else {
			let latte = Self.isLatte(path) ? LatteCode(template: text, index: index) : nil
			source = latte?.source ?? text
			names = nil
			self.latte = latte
			return
		}
		latte = nil
		let names = NEONNames(source: text)
		var php = Array("<?php\n".utf8)
		var segments: [Segment] = []
		for reference in names.references {
			// A member may be a method or a constant: both are asked, the likelier first.
			let endings: [String]
			if let member = reference.member {
				endings = member.contains(where: \.isLowercase) ? ["();", ";"] : [";", "();"]
			} else {
				endings = ["::class;"]
			}
			for ending in endings {
				if text[reference.range.lowerBound] != UInt8(ascii: "\\") { php.append(UInt8(ascii: "\\")) }
				segments.append(Segment(php: php.count, range: reference.range))
				php += text[reference.range]
				php += Array((ending + "\n").utf8)
			}
		}
		source = php
		self.names = names
		self.segments = segments
	}

	/// Where the byte `offset` of the file is in `source`, the likeliest place first.
	func offsets(of offset: Int) -> [Int] {
		if let latte { return latte.offset(of: offset).map { [$0] } ?? [] }
		guard names != nil else { return [offset] }
		return segments.filter { $0.range.lowerBound <= offset && offset <= $0.range.upperBound }
			.map { $0.php + offset - $0.range.lowerBound }
	}

	/// Ranges of `source` as ranges of the file, in order and once each.
	func original(_ ranges: [Range<Int32>]) -> [Range<Int32>] {
		guard !isPHP else { return ranges.sorted { $0.lowerBound < $1.lowerBound } }
		let mapped = ranges.compactMap { range -> Range<Int32>? in
			if let latte { return latte.original(range) }
			let start = Int(range.lowerBound)
			guard let segment = segments.last(where: { $0.php <= start }) else { return nil }
			let lower = segment.range.lowerBound + start - segment.php
			guard lower + range.count <= segment.range.upperBound else { return nil }
			return Int32(lower)..<Int32(lower + range.count)
		}
		return Set(mapped).sorted { $0.lowerBound < $1.lowerBound }
	}
}

/// Classes a NEON file names that are declared nowhere.
nonisolated enum NEONInspection {
	/// Needs a complete index. Parameters and quoted text are not checked, and a name that is
	/// a namespace of known declarations is taken for one.
	static func problems(in source: [UInt8], index: PHPIndex) -> [PHPInspection] {
		NEONNames(source: source).references.compactMap { reference in
			guard !reference.inParameters, !reference.quoted, reference.type.contains("\\"),
			      index.declarations(of: reference.type, in: .type).isEmpty, !index.hasNamespace(reference.type) else { return nil }
			let written = source[reference.range]
			let end = written.firstIndex(of: UInt8(ascii: ":")) ?? written.endIndex
			return PHPInspection(kind: .unknownClass, name: reference.type, range: reference.range.lowerBound..<end)
		}
	}
}
