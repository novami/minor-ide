import Foundation

/// A name of HTML or CSS to offer.
nonisolated struct WebItem {
	let name: String
	/// What goes in, when it is not the name. `$0` is where the caret goes.
	var text: String?
	var detail: String?
	var kind = 10
}

extension Project {
	nonisolated static func webList(_ items: [WebItem], at place: LSPRange) -> CompletionList {
		var list = CompletionList(["isIncomplete": .bool(false), "items": .array(items.enumerated().map { number, item in
			var json: [String: JSONValue] = [
				"label": .string(item.name), "filterText": .string(item.name), "sortText": .string(String(100_000 + number)), "kind": .number(Double(item.kind)),
				"textEdit": ["range": place.json, "newText": .string(item.text ?? item.name)],
			]
			if item.text?.contains("$") == true { json["insertTextFormat"] = .number(2) }
			if let detail = item.detail, !detail.isEmpty { json["detail"] = .string(detail) }
			return .object(json)
		})])
		list.matchesRanges = true
		return list
	}

	/// Completion of elements, attributes, properties and their values in HTML, Latte and CSS. In a Vue component, whose server
	/// knows them, only of the variables of the whole project. Elsewhere asks `other`.
	func webCompletion(for doc: FileDocument, else other: LocalCompletion?) -> LocalCompletion? {
		guard let language = doc.text.language?.name else { return other }
		let isStyle = language == SyntaxLanguage.css.name, isLatte = language == SyntaxLanguage.latte.name, isVue = language == SyntaxLanguage.vue.name
		let ending = doc.url?.pathExtension.lowercased()
		// XML has the same language and other names.
		guard isStyle || isLatte || isVue || language == SyntaxLanguage.html.name && [nil, "html", "htm"].contains(ending) else { return other }
		let path = doc.url.flatMap { paths.relative($0.standardizedFileURL.path) } ?? ""
		return { [weak self] offset, rope in
			guard rope.byteCount <= 1 << 20 else { return await other?(offset, rope) ?? CompletionList(.null) }
			let place = await Task.detached(priority: .userInitiated) { () -> WebPlace? in
				let text = rope.bytes(in: 0..<offset)
				if WebPlace.isInVariable(text) {
					return .variable((text.lastIndex { !StyleSheet.isName($0) } ?? -1) + 1..<offset)
				}
				if isVue { return nil }
				return isStyle ? WebPlace.style(text, lineComments: ending != "css")
					: WebPlace.markup(text, isLatte: isLatte) { WebNames.shared.elements[$0]?.isVoid == true }
			}.value
			guard let self, let place else { return await other?(offset, rope) ?? CompletionList(.null) }
			let end = rope.lineRange(rope.line(containing: offset)).upperBound
			let rest = rope.string(in: offset..<min(end, offset + 200)).trimmingCharacters(in: .whitespacesAndNewlines)
			let range = LSPRange(start: rope.position(ofByte: place.range.lowerBound, encoding: .utf16), end: rope.position(ofByte: offset, encoding: .utf16))
			let items = await webItems(place, rest: rest, isLatte: isLatte, path: path)
			return Self.webList(items, at: range)
		}
	}

	/// `rest` is the text after the caret on its line.
	private func webItems(_ place: WebPlace, rest: String, isLatte: Bool, path: String) async -> [WebItem] {
		let names = WebNames.shared
		switch place {
		case .element, .selector: return names.elements.keys.sorted().map { WebItem(name: $0) }
		case .closing(_, let open):
			guard let open else { return [] }
			return [WebItem(name: open, text: rest.hasPrefix(">") ? nil : open + ">")]
		case .attribute(_, let element, let present):
			return (names.attributes(of: element) + (isLatte ? WebNames.latte : [])).filter { !present.contains($0.name) }.map {
				WebItem(name: $0.name, text: $0.isFlag || rest.hasPrefix("=") ? nil : $0.name + "=\"$0\"")
			}
		case .attributeValue(_, let element, let attribute):
			return names.attributes(of: element).first { $0.name == attribute }?.values.map { WebItem(name: $0, kind: 12) } ?? []
		case .property:
			return names.properties.keys.sorted().map { WebItem(name: $0, text: rest.hasPrefix(":") ? nil : rest.isEmpty ? $0 + ": $0;" : $0 + ": ") }
		case .value(_, let property):
			return (names.properties[property] ?? ["var()"]).map {
				WebItem(name: $0, text: $0 == "var()" ? "var(--$0)" : $0.hasSuffix("()") ? $0.dropLast() + "$0)" : nil, kind: 12)
			}
		case .rule: return names.rules.sorted().map { WebItem(name: $0, kind: 14) }
		case .pseudo: return names.pseudos.sorted().map { WebItem(name: $0, text: $0.hasSuffix("()") ? $0.dropLast() + "$0)" : nil, kind: 14) }
		case .className:
			return await searchClasses(nil) { index, _ in index.classes(from: path).map { WebItem(name: $0.name, detail: LatteNavigation.name($0.path), kind: 7) } }
		case .variable:
			return await searchWebFiles { files, _, read in
				var seen: Set<String> = [], items: [WebItem] = []
				for file in files where StyleIndex.isStyle(file) || ["vue", "html", "htm", "latte"].contains((file as NSString).pathExtension.lowercased()) {
					guard let source = read(file) else { continue }
					for (name, value) in WebPlace.variables(in: source) where seen.insert(name).inserted { items.append(WebItem(name: name, detail: value, kind: 6)) }
				}
				return items.sorted { $0.name < $1.name }
			}
		}
	}
}
