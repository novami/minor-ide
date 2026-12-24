import Foundation

/// Compares a file with a JSON Schema. Of the standard it knows what describes the form of configuration
/// files: types, keys, items, choices and references inside the schema. Anything else is not held against a file.
nonisolated struct DataSchema: Sendable {
	private let root: JSONValue
	private let isYAML: Bool
	private static let maxProblems = 100

	init(_ root: JSONValue, yaml: Bool) { (self.root, isYAML) = (root, yaml) }

	func problems(in node: DataNode) -> [DataProblem] {
		var found: [DataProblem] = []
		check(node, root, &found, depth: 0)
		return Array(found.prefix(Self.maxProblems))
	}

	private func resolved(_ schema: JSONValue, depth: Int = 0) -> JSONValue {
		guard depth < 20, let reference = schema["$ref"]?.stringValue else { return schema }
		guard reference.hasPrefix("#") else { return .bool(true) }
		var target: JSONValue? = root
		for part in reference.dropFirst().split(separator: "/") {
			target = target?[String(part.replacing("~1", with: "/").replacing("~0", with: "~"))]
		}
		return resolved(target ?? .bool(true), depth: depth + 1)
	}

	private func check(_ node: DataNode, _ schema: JSONValue, _ found: inout [DataProblem], depth: Int) {
		guard depth < 100, found.count < Self.maxProblems else { return }
		let schema = resolved(schema)
		guard case .object(let rules) = schema else { return }
		if case .unknown = node.value { return }
		// An expression is replaced by a value later.
		if case .string(let text) = node.value, text.contains("${") { return }
		for part in rules["allOf"]?.arrayValue ?? [] { check(node, part, &found, depth: depth + 1) }
		if let choices = rules["oneOf"]?.arrayValue ?? rules["anyOf"]?.arrayValue { checkChoices(node, choices, &found, depth) }
		let types = rules["type"]?.stringValue.map { [$0] } ?? rules["type"]?.arrayValue?.compactMap(\.stringValue) ?? []
		if !types.isEmpty, !types.contains(where: { matches(node, $0) }) {
			found.append(DataProblem(kind: .wrongType(expected: types), range: firstLine(node)))
			return
		}
		if let values = rules["enum"]?.arrayValue ?? rules["const"].map({ [$0] }), !values.contains(where: { equals(node, $0) }) {
			found.append(DataProblem(kind: .notOneOf(values.compactMap(\.stringValue)), range: firstLine(node)))
		}
		if case .list(let items) = node.value, let rule = rules["items"], case .object = rule {
			for item in items { check(item, rule, &found, depth: depth + 1) }
		}
		if case .map(let entries) = node.value { checkKeys(entries, node, rules, &found, depth) }
	}

	private func checkKeys(_ entries: [DataNode.Entry], _ node: DataNode, _ rules: [String: JSONValue], _ found: inout [DataProblem], _ depth: Int) {
		var properties: [String: JSONValue] = [:], patterns: [String: JSONValue] = [:]
		if case .object(let all)? = rules["properties"] { properties = all }
		if case .object(let all)? = rules["patternProperties"] { patterns = all }
		for entry in entries where entry.key != "<<" {
			if let rule = properties[entry.key] {
				check(entry.value, rule, &found, depth: depth + 1)
			} else if let rule = patterns.first(where: { Self.matches(entry.key, $0.key) })?.value {
				check(entry.value, rule, &found, depth: depth + 1)
			} else if rules["additionalProperties"] == .bool(false) {
				found.append(DataProblem(kind: .unknownKey(entry.key, known: Self.similar(to: entry.key, in: Array(properties.keys))), range: entry.keyRange))
			} else if let rule = rules["additionalProperties"], case .object = rule {
				check(entry.value, rule, &found, depth: depth + 1)
			}
		}
		// What a merge brings in is not seen here.
		guard !entries.contains(where: { $0.key == "<<" }) else { return }
		for name in rules["required"]?.arrayValue?.compactMap(\.stringValue) ?? [] where !entries.contains(where: { $0.key == name }) {
			found.append(DataProblem(kind: .missingKey(name), range: entries.first?.keyRange ?? firstLine(node)))
		}
	}

	/// A schema of the project may be hostile: a pattern with groups could take forever, so it fits any key.
	private static func matches(_ key: String, _ pattern: String) -> Bool {
		guard !pattern.contains("("), key.utf8.count <= 200, pattern.utf8.count <= 200, pattern.count(where: { "*+{".contains($0) }) <= 2 else { return true }
		return key.range(of: pattern, options: .regularExpression) != nil
	}

	/// The problems of the choice that fits best: the only one of the type of the value, else the one with the fewest.
	private func checkChoices(_ node: DataNode, _ choices: [JSONValue], _ found: inout [DataProblem], _ depth: Int) {
		var best: [DataProblem]?
		var expected: [String] = []
		for choice in choices {
			var problems: [DataProblem] = []
			check(node, choice, &problems, depth: depth + 1)
			if problems.isEmpty { return }
			if problems.count == 1, case .wrongType(let types) = problems[0].kind, problems[0].range == firstLine(node) {
				expected += types.filter { !expected.contains($0) }
				continue
			}
			if best.map({ problems.count < $0.count }) != false { best = problems }
		}
		found += best ?? (expected.isEmpty ? [] : [DataProblem(kind: .wrongType(expected: expected), range: firstLine(node))])
	}

	private func matches(_ node: DataNode, _ type: String) -> Bool {
		switch (node.value, type) {
		case (.null, "null"), (.bool, "boolean"), (.number, "number"), (.string, "string"), (.list, "array"), (.map, "object"): true
		case (.number(let number), "integer"): number == number.rounded()
		// Without quotes YAML reads `8080` and `true` as something else than the text most tools make of them. A key
		// without a value is as good as missing.
		case (.number, "string"), (.bool, "string"): isYAML
		case (.null, _): isYAML
		default: false
		}
	}

	private func equals(_ node: DataNode, _ value: JSONValue) -> Bool {
		switch (node.value, value) {
		case (.string(let a), .string(let b)): a == b
		case (.number(let a), .number(let b)): a == b
		case (.bool(let a), .bool(let b)): a == b
		case (.null, .null): true
		case (.null, _), (.number, .string), (.bool, .string): isYAML
		default: false
		}
	}

	/// A map or a list is not underlined whole.
	private func firstLine(_ node: DataNode) -> Range<Int> {
		switch node.value {
		case .map(let entries): entries.first?.keyRange ?? node.range
		case .list(let items): items.first.map { node.range.lowerBound..<max(node.range.lowerBound + 1, min($0.range.lowerBound, node.range.upperBound)) } ?? node.range
		default: node.range
		}
	}

	/// The key that was probably meant.
	static func similar(to key: String, in keys: [String]) -> String? {
		func distance(_ a: [Character], _ b: [Character]) -> Int {
			var row = Array(0...b.count)
			for i in a.indices {
				var corner = row[0]
				row[0] = i + 1
				for j in b.indices {
					let cost = min(row[j + 1] + 1, row[j] + 1, corner + (a[i] == b[j] ? 0 : 1))
					corner = row[j + 1]
					row[j + 1] = cost
				}
			}
			return row[b.count]
		}
		func plain(_ text: String) -> [Character] { Array(text.lowercased().replacing("-", with: "_")) }
		let wanted = plain(key)
		return keys.map { ($0, distance(wanted, plain($0))) }.filter { $0.1 <= max(1, min(2, wanted.count / 3)) }.min { ($0.1, $0.0) < ($1.1, $1.0) }?.0
	}
}
