/// A second server that knows some files of another one better, as the server of Vue those `.vue` files that TypeScript
/// handles too. The first one keeps it informed about the documents, asks it as well and joins the answers,
/// so nobody else has to know that there are two.
nonisolated public struct CompanionServer: Sendable {
	public let server: LanguageServer
	/// Ending of the files it knows, with the dot.
	public let ending: String

	public init(_ server: LanguageServer, ending: String) { (self.server, self.ending) = (server, ending) }

	func serves(_ uri: String) -> Bool { uri.hasSuffix(ending) }

	/// Marks an item of completion that came from here, it can be asked about only here.
	private static let mark = "minorideCompanion"

	/// The answer to a request, nil when the first server alone should give it.
	func answer(_ method: String, _ params: JSONValue, first: @Sendable () async throws -> JSONValue) async throws -> JSONValue? {
		if method == "completionItem/resolve" {
			guard case .object(var item) = params, item.removeValue(forKey: Self.mark) != nil else { return nil }
			return try await server.request(method, .object(item))
		}
		guard let uri = params["textDocument"]?["uri"]?.stringValue, serves(uri) else { return nil }
		switch method {
		case "textDocument/completion":
			async let other = try? server.request(method, Self.withoutTrigger(params))
			let own = try? await first()
			return Self.joined(own ?? .null, await other ?? .null)
		case "textDocument/hover":
			async let other = try? server.request(method, params)
			let own = try? await first()
			return Self.described(own ?? .null, await other ?? .null)
		case "textDocument/formatting", "textDocument/rangeFormatting":
			return try await server.request(method, params)
		default: return nil
		}
	}

	/// The character is one of the first server, not of this one.
	private static func withoutTrigger(_ params: JSONValue) -> JSONValue {
		guard case .object(var object) = params else { return params }
		object["context"] = ["triggerKind": 1]
		return .object(object)
	}

	static func joined(_ own: JSONValue, _ other: JSONValue) -> JSONValue {
		let marked = items(other).map { item -> JSONValue in
			guard case .object(var object) = item else { return item }
			object[mark] = true
			return .object(object)
		}
		return [
			"isIncomplete": .bool(own["isIncomplete"] == .bool(true) || other["isIncomplete"] == .bool(true)),
			"items": .array(items(own) + marked),
		]
	}

	/// The items of a list with its defaults written into each.
	private static func items(_ list: JSONValue) -> [JSONValue] {
		let items = list.arrayValue ?? list["items"]?.arrayValue ?? []
		guard case .object(var defaults)? = list["itemDefaults"] else { return items }
		let range = defaults.removeValue(forKey: "editRange")
		return items.map { item in
			guard case .object(var object) = item else { return item }
			object.merge(defaults) { own, _ in own }
			if let range, object["textEdit"] == nil, let text = object["textEditText"] ?? object["insertText"] ?? object["label"] {
				var edit: [String: JSONValue] = ["newText": text]
				if range["insert"] != nil { (edit["insert"], edit["replace"]) = (range["insert"], range["replace"]) } else { edit["range"] = range }
				object["textEdit"] = .object(edit)
			}
			return .object(object)
		}
	}

	/// What each of them says, once.
	static func described(_ own: JSONValue, _ other: JSONValue) -> JSONValue {
		guard let more = other["contents"], Markup(more) != nil else { return own }
		guard let first = own["contents"], Markup(first) != nil else { return other }
		let texts = [first, more].map { $0["value"]?.stringValue ?? $0.stringValue ?? "" }
		var result: [String: JSONValue] = ["contents": ["kind": "markdown", "value": .string(texts.joined(separator: "\n\n"))]]
		result["range"] = own["range"] ?? other["range"]
		return .object(result)
	}
}
