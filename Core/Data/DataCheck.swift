import Foundation

/// The check of a YAML or JSON document: its form, then the schema its place or its text names.
nonisolated struct DataCheck: Sendable {
	static let maxSize = 2 << 20
	private static let cache = Cache()

	/// Of the file, below the project.
	let path: String
	/// Reads a schema that lies in the project, by its path from the file.
	let read: @Sendable (String) -> Data?

	func problems(in source: [UInt8], yaml: Bool) -> [DataProblem] {
		guard source.count <= Self.maxSize else { return [] }
		// Comments and commas at the end are common in these.
		let isLoose = !yaml && !path.lowercased().hasSuffix(".json") || path.hasSuffix("tsconfig.json") || path.contains(".vscode/") || path.contains("devcontainer")
		if isLoose { return [] }
		let (documents, problems) = DataParser.parse(source, yaml: yaml)
		// A template of another tool (`{{ .Values.x }}`, `{% if %}`) is no YAML before it is filled in.
		if yaml, documents.isEmpty, !problems.isEmpty, Self.isTemplate(source) { return [] }
		guard let schema = schema(of: source, documents.first, yaml: yaml) else { return problems }
		return problems + documents.flatMap(schema.problems)
	}

	private static func isTemplate(_ source: [UInt8]) -> Bool {
		source.indices.dropLast().contains { at in
			source[at] == 0x7B && (source[at + 1] == 0x25 || source[at + 1] == 0x7B && (at == 0 || source[at - 1] != 0x24))
		}
	}

	private func schema(of source: [UInt8], _ document: DataNode?, yaml: Bool) -> DataSchema? {
		if let named = Self.named(in: source, document, yaml: yaml) {
			// One of the web is not fetched.
			guard !named.contains("://") else { return builtIn(yaml: yaml) }
			return read(named).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }.map { DataSchema($0, yaml: yaml) }
		}
		return builtIn(yaml: yaml)
	}

	/// `"$schema": "…"`, in YAML the comment `# yaml-language-server: $schema=…` at the start.
	private static func named(in source: [UInt8], _ document: DataNode?, yaml: Bool) -> String? {
		if yaml {
			let head = String(decoding: source.prefix(1000), as: UTF8.self)
			return head.firstMatch(of: #/(?m)^#\s*yaml-language-server:\s*\$schema=(\S+)/#).map { String($0.1) }
		}
		guard case .map(let entries)? = document?.value, case .string(let name)? = entries.first(where: { $0.key == "$schema" })?.value.value else { return nil }
		return name
	}

	private func builtIn(yaml: Bool) -> DataSchema? {
		let name = (path as NSString).lastPathComponent.lowercased()
		let text: String
		if yaml, name.wholeMatch(of: #/(docker-)?compose([.\-].+)?\.ya?ml/#) != nil { text = BuiltInSchemas.compose } else if yaml, ("/" + path).contains("/.github/workflows/") {
			text = BuiltInSchemas.workflow
		} else if yaml, name == "action.yml" || name == "action.yaml" { text = BuiltInSchemas.action } else if !yaml, name == "composer.json" { text = BuiltInSchemas.composer } else { return nil }
		return Self.cache.schema(text).map { DataSchema($0, yaml: yaml) }
	}

	private final class Cache: @unchecked Sendable {
		private let lock = NSLock()
		private var known: [String: JSONValue] = [:]
		func schema(_ text: String) -> JSONValue? {
			lock.withLock {
				if let found = known[text] { return found }
				known[text] = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
				return known[text]
			}
		}
	}
}
