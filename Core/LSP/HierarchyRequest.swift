import Foundation

/// A function or type of `textDocument/prepareCallHierarchy` and `prepareTypeHierarchy`.
nonisolated public struct HierarchyItem: Sendable, Equatable {
	public let name: String
	/// LSP `SymbolKind`.
	public let kind: Int
	/// Its name where it is declared.
	public let location: Location
	/// The calls found, in the caller's file.
	public var calls: [LSPRange] = []
	/// What the server wants back in the next request.
	let json: JSONValue

	public init?(_ json: JSONValue) {
		guard let name = json["name"]?.stringValue, let uri = json["uri"]?.stringValue,
		      let range = LSPRange(json["selectionRange"]) ?? LSPRange(json["range"]) else { return nil }
		(self.name, self.json) = (name, json)
		kind = json["kind"]?.intValue ?? 0
		location = Location(uri: uri, range: range)
	}

	public var isInterface: Bool { kind == 11 }

	/// Tells whether two items are the same declaration.
	public var key: String { "\(location.uri)#\(location.range.start.line):\(location.range.start.character)" }
}

nonisolated public enum HierarchyKind: Sendable {
	case callers, callees, supertypes, subtypes

	var method: String {
		switch self {
		case .callers: "callHierarchy/incomingCalls"
		case .callees: "callHierarchy/outgoingCalls"
		case .supertypes: "typeHierarchy/supertypes"
		case .subtypes: "typeHierarchy/subtypes"
		}
	}
}

nonisolated extension LanguageServer {
	/// The function (or the type) at `offset` of an open document, nil when there is none.
	public func hierarchyItem(ofTypes: Bool, uri: String, offset: Int, in rope: Rope) async throws -> HierarchyItem? {
		let method = ofTypes ? "textDocument/prepareTypeHierarchy" : "textDocument/prepareCallHierarchy"
		let json = try await request(method, ["textDocument": ["uri": .string(uri)], "position": rope.position(ofByte: offset, encoding: positionEncoding).json])
		return json.arrayValue?.first.flatMap(HierarchyItem.init)
	}

	public func hierarchy(_ kind: HierarchyKind, of item: HierarchyItem) async throws -> [HierarchyItem] {
		let found = try await request(kind.method, ["item": item.json]).arrayValue ?? []
		return found.compactMap { entry in
			switch kind {
			case .supertypes, .subtypes: return HierarchyItem(entry)
			case .callers, .callees:
				var item = entry[kind == .callers ? "from" : "to"].flatMap(HierarchyItem.init)
				item?.calls = (entry["fromRanges"]?.arrayValue ?? []).compactMap { LSPRange($0) }
				return item
			}
		}
	}
}
