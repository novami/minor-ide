import Foundation

/// Where the code that runs comes from: a source map (version 3) of a script made from TypeScript, Vue or several files.
/// Lines and columns count from 0.
nonisolated struct SourceMap: Sendable {
	struct Segment: Equatable, Sendable {
		let line: Int32
		let column: Int32
		/// Of `sources`, -1 for code that comes from none.
		let source: Int32
		let sourceLine: Int32
		let sourceColumn: Int32
	}

	private static let maxSize = 64 << 20

	/// As written, after `sourceRoot`.
	private(set) var sources: [String] = []
	/// In the order of the script.
	private(set) var segments: [Segment] = []
	/// By source, the first place in the script for every line that has code.
	private var starts: [Int32: [(sourceLine: Int32, line: Int32, column: Int32)]] = [:]

	init?(_ data: Data) {
		guard data.count <= Self.maxSize, let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
		if let sections = object["sections"] as? [[String: Any]] {
			for section in sections {
				guard let map = section["map"] as? [String: Any], let offset = section["offset"] as? [String: Int] else { continue }
				add(map, line: Int32(clamping: offset["line"] ?? 0), column: Int32(clamping: offset["column"] ?? 0))
			}
		} else {
			add(object, line: 0, column: 0)
		}
		guard !segments.isEmpty else { return nil }
		segments.sort { ($0.line, $0.column) < ($1.line, $1.column) }
		var first: [Int32: [Int32: (Int32, Int32)]] = [:]
		for segment in segments where segment.source >= 0 && first[segment.source]?[segment.sourceLine] == nil {
			first[segment.source, default: [:]][segment.sourceLine] = (segment.line, segment.column)
		}
		starts = first.mapValues { lines in lines.map { ($0.key, $0.value.0, $0.value.1) }.sorted { $0.0 < $1.0 } }
	}

	/// The map of a `sourceMappingURL` that holds it, `data:application/json;base64,…`.
	init?(dataURL: String) {
		guard dataURL.hasPrefix("data:"), let comma = dataURL.firstIndex(of: ",") else { return nil }
		let text = String(dataURL[dataURL.index(after: comma)...])
		let data = dataURL[..<comma].hasSuffix(";base64") ? Data(base64Encoded: text) : text.removingPercentEncoding.map { Data($0.utf8) }
		guard let data else { return nil }
		self.init(data)
	}

	private mutating func add(_ map: [String: Any], line: Int32, column: Int32) {
		guard let mappings = map["mappings"] as? String else { return }
		let root = map["sourceRoot"] as? String ?? "", first = Int32(sources.count)
		let names = (map["sources"] as? [Any] ?? []).map { $0 as? String ?? "" }
		sources += names.map { root.isEmpty || $0.isEmpty ? $0 : (root.hasSuffix("/") ? root : root + "/") + $0 }
		var at = line, base = column, now = [Int32](repeating: 0, count: 4), fields: [Int32] = [], value: Int64 = 0, shift: Int64 = 0
		func end(_ fields: [Int32], _ now: inout [Int32], _ segments: inout [Segment]) {
			guard let own = fields.first else { return }
			now[0] = now[0] &+ own
			let hasSource = fields.count >= 4
			if hasSource { for i in 1...3 { now[i] = now[i] &+ fields[i] } }
			let isValid = hasSource && now[1] >= 0 && Int(now[1]) < names.count && now[2] >= 0
			segments.append(Segment(line: at, column: base &+ now[0], source: isValid ? first + now[1] : -1, sourceLine: isValid ? now[2] : 0, sourceColumn: isValid ? max(0, now[3]) : 0))
		}
		for byte in mappings.utf8 {
			switch byte {
			case UInt8(ascii: ","), UInt8(ascii: ";"):
				end(fields, &now, &segments)
				fields.removeAll(keepingCapacity: true)
				if byte == UInt8(ascii: ";") {
					at &+= 1
					base = 0
					now[0] = 0
				}
			default:
				guard let digit = Self.digit(byte), shift < 32 else { return }
				value |= Int64(digit & 31) << shift
				if digit & 32 != 0 {
					shift += 5
				} else {
					fields.append(Int32(truncatingIfNeeded: value & 1 == 1 ? -(value >> 1) : value >> 1))
					(value, shift) = (0, 0)
				}
			}
		}
		end(fields, &now, &segments)
	}

	private static func digit(_ byte: UInt8) -> UInt8? {
		switch byte {
		case UInt8(ascii: "A")...UInt8(ascii: "Z"): byte - 65
		case UInt8(ascii: "a")...UInt8(ascii: "z"): byte - 71
		case UInt8(ascii: "0")...UInt8(ascii: "9"): byte + 4
		case UInt8(ascii: "+"): 62
		case UInt8(ascii: "/"): 63
		default: nil
		}
	}

	/// The line of a source that the place in the script comes from.
	func original(line: Int, column: Int) -> (source: Int, line: Int)? { place(line: line, column: column).map { ($0.source, $0.line) } }

	/// With the column where its part of the line starts.
	func place(line: Int, column: Int) -> (source: Int, line: Int, column: Int)? {
		var low = 0, high = segments.count
		while low < high {
			let middle = (low + high) / 2, segment = segments[middle]
			if (Int(segment.line), Int(segment.column)) <= (line, column) { low = middle + 1 } else { high = middle }
		}
		// Before the first segment of its line the first one tells.
		let found = low > 0 && Int(segments[low - 1].line) == line ? segments[low - 1] : low < segments.count && Int(segments[low].line) == line ? segments[low] : nil
		return found.flatMap { $0.source >= 0 ? (Int($0.source), Int($0.sourceLine), Int($0.sourceColumn)) : nil }
	}

	/// Where the script has the line of the source, or the next one that has code.
	func generated(source: Int, line: Int) -> (line: Int, column: Int)? {
		starts[Int32(source)]?.first { Int($0.sourceLine) >= line }.map { (Int($0.line), Int($0.column)) }
	}
}
