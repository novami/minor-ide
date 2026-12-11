import Foundation

/// Navigate › Go to Symbol: classes, functions, constants and class members of the project's
/// own files whose name matches a fuzzy query. `Class::member` narrows members to a class.
/// Built-in declarations (stubs, listed by absolute path) are left out.
nonisolated public enum PHPSymbolSearch {
	public struct Match: Equatable, Sendable {
		public let path: String
		/// As shown: `findById`, `$name`, `UserRepository`.
		public let name: String
		/// The namespace of a type or function, the class of a member.
		public let container: String
		public let kind: PHPSymbol.Kind
		public let nameRange: Range<Int32>
		public let score: Int
	}

	public static func search(_ query: String, in index: PHPIndex, limit: Int = 100) -> [Match] {
		let text = query.trimmingCharacters(in: .whitespaces)
		let parts = text.components(separatedBy: "::")
		let typeQuery = parts.count > 1 ? FuzzyQuery(parts[0]) : nil
		let nameQuery = FuzzyQuery(parts.count > 1 ? parts[1] : text)
		guard !nameQuery.isEmpty || typeQuery?.isEmpty == false else { return [] }
		var scratch = FuzzyQuery.Scratch()
		var found: [Match] = []
		func score(_ q: FuzzyQuery, _ name: String) -> Int? {
			q.isEmpty ? 0 : q.score(FuzzyPath(name), &scratch)
		}
		for (path, symbols) in index.allSymbols() where !path.hasPrefix("/") {
			for symbol in symbols {
				let (namespace, short) = split(symbol.name)
				if let typeQuery {
					guard !symbol.members.isEmpty, let typeScore = score(typeQuery, short) else { continue }
					for member in symbol.members {
						guard let s = score(nameQuery, member.name) else { continue }
						found.append(Match(path: path, name: shown(member), container: short, kind: member.kind,
						                   nameRange: member.nameRange, score: typeScore + s))
					}
					continue
				}
				// Types a little ahead of members with the same name.
				if let s = score(nameQuery, short) {
					found.append(Match(path: path, name: short, container: namespace, kind: symbol.kind,
					                   nameRange: symbol.nameRange, score: s + 2))
				}
				for member in symbol.members {
					guard let s = score(nameQuery, member.name) else { continue }
					found.append(Match(path: path, name: shown(member), container: short, kind: member.kind,
					                   nameRange: member.nameRange, score: s))
				}
			}
		}
		found.sort { a, b in
			if a.score != b.score { return a.score > b.score }
			if a.name.count != b.name.count { return a.name.count < b.name.count }
			return (a.name, a.path) < (b.name, b.path)
		}
		return Array(found.prefix(limit))
	}

	private static func split(_ name: String) -> (namespace: String, short: String) {
		let plain = name.hasPrefix("\\") ? String(name.dropFirst()) : name
		guard let slash = plain.lastIndex(of: "\\") else { return ("", plain) }
		return (String(plain[..<slash]), String(plain[plain.index(after: slash)...]))
	}

	private static func shown(_ member: PHPSymbol) -> String {
		member.kind == .property ? "$" + member.name : member.name
	}
}
