import Foundation

/// Declarations of all indexed PHP files, looked up by fully qualified name. Thread-safe.
/// One name may be declared in several places (conditional declarations, copies in `vendor/`).
nonisolated public final class PHPIndex: @unchecked Sendable {
	/// Names that cannot collide with each other.
	public enum Space: Hashable, Sendable {
		case type, function, constant
	}

	public struct Declaration: Equatable, Sendable {
		public let path: String
		public let symbol: PHPSymbol
	}

	/// Of PHP itself: its stubs are outside of the project, listed by their absolute path.
	static func isBuiltIn(_ path: String) -> Bool { path.hasPrefix("/") }

	private struct Key: Hashable {
		let space: Space
		let name: String

		/// PHP ignores case in names, except in the last part of a constant.
		init(_ space: Space, _ name: String) {
			self.space = space
			let plain = name.hasPrefix("\\") ? String(name.dropFirst()) : name
			guard space == .constant else {
				self.name = plain.lowercased()
				return
			}
			let split = plain.lastIndex(of: "\\").map { plain.index(after: $0) } ?? plain.startIndex
			self.name = plain[..<split].lowercased() + plain[split...]
		}

		init(_ symbol: PHPSymbol) {
			self.init(PHPIndex.space(of: symbol), symbol.name)
		}
	}

	private let lock = NSLock()
	private var files: [String: [PHPSymbol]] = [:]
	/// Where a name is declared: the file and the position among its declarations. A search through all of them
	/// would be slow for built-in names, a single file has thousands.
	private struct Place {
		let path: String
		let position: Int
	}
	private var places: [Key: [Place]] = [:]

	public init() {}

	/// Parses `source` and replaces what `path` declared before. Call off the main thread,
	/// and not concurrently for the same path (the older source could win).
	public func update(_ path: String, source: [UInt8]) {
		let symbols = PHPSymbolCollector.symbols(in: PHPParser.parse(source))
		lock.withLock {
			drop(path)
			files[path] = symbols
			for (position, symbol) in symbols.enumerated() { places[Key(symbol), default: []].append(Place(path: path, position: position)) }
		}
	}

	/// With files of the editors that are not saved yet read from their text. The index itself knows only what is on the disk,
	/// so its places in such files are not where they are now.
	func with(unsaved texts: [String: [UInt8]]) -> PHPIndex {
		guard !texts.isEmpty else { return self }
		let copy = PHPIndex()
		(copy.files, copy.places) = lock.withLock { (files, places) }
		for (path, source) in texts { copy.update(path, source: source) }
		return copy
	}

	/// Forgets a file, or every file in a folder.
	public func remove(_ path: String) {
		lock.withLock {
			if files[path] != nil { return drop(path) }
			let prefix = path + "/"
			for file in files.keys.filter({ $0.hasPrefix(prefix) }) { drop(file) }
		}
	}

	/// Whether a method of this name (lowercase) is declared anywhere but at `targets`.
	func declaresMethod(named name: String, besides targets: Set<PHPUsages.Target>) -> Bool {
		lock.withLock {
			files.contains { path, symbols in
				symbols.contains { type in
					type.members.contains {
						$0.kind == .method && $0.name.lowercased() == name && !targets.contains(.init(path: path, start: $0.nameRange.lowerBound))
					}
				}
			}
		}
	}

	/// Whether a type extends, implements or uses one with this short name (lowercase).
	func hasHeirs(ofTypeNamed name: String) -> Bool {
		lock.withLock {
			files.values.contains { symbols in
				symbols.contains { type in
					[type.extends, type.implements, type.traits].contains { $0.contains { PHPDefinition.short($0).lowercased() == name } }
				}
			}
		}
	}

	/// The `__call` and `__callStatic` methods of all indexed classes.
	func magicCalls() -> [(path: String, type: PHPSymbol, member: PHPSymbol)] {
		lock.withLock {
			files.flatMap { path, symbols in
				symbols.flatMap { type in
					type.members.filter { ["__call", "__callstatic"].contains($0.name.lowercased()) }.map { (path, type, $0) }
				}
			}
		}
	}

	/// The classes and enums that use a trait, directly or through other traits, ordered by path.
	func users(ofTrait name: String, limit: Int) -> [(path: String, symbol: PHPSymbol)] {
		lock.withLock {
			var result: [(path: String, symbol: PHPSymbol)] = [], seen: Set<String> = [], wanted: Set<String> = [name.lowercased()]
			while !wanted.isEmpty {
				seen.formUnion(wanted)
				var next: Set<String> = []
				for (path, symbols) in files {
					for symbol in symbols where !symbol.traits.isEmpty && symbol.traits.contains(where: { wanted.contains($0.lowercased()) }) {
						if symbol.kind != .traitType { result.append((path, symbol)) } else if !seen.contains(symbol.name.lowercased()) { next.insert(symbol.name.lowercased()) }
					}
				}
				wanted = next
			}
			return Array(result.sorted { ($0.path, $0.symbol.nameRange.lowerBound) < ($1.path, $1.symbol.nameRange.lowerBound) }.prefix(limit))
		}
	}

	public func symbols(in path: String) -> [PHPSymbol] {
		lock.withLock { files[path] ?? [] }
	}

	/// Every indexed file with its declarations (a copy).
	func allSymbols() -> [String: [PHPSymbol]] {
		lock.withLock { files }
	}

	/// Declarations of a fully qualified name, ordered by path.
	public func declarations(of name: String, in space: Space) -> [Declaration] {
		let key = Key(space, name)
		return lock.withLock {
			(places[key] ?? []).sorted { ($0.path, $0.position) < ($1.path, $1.position) }.compactMap { place in
				files[place.path].map { Declaration(path: place.path, symbol: $0[place.position]) }
			}
		}
	}

	/// Whether anything is declared inside the namespace.
	func hasNamespace(_ name: String) -> Bool {
		let prefix = name.lowercased() + "\\"
		// Keys have the namespace in lowercase.
		return lock.withLock { places.keys.contains { $0.name.hasPrefix(prefix) } }
	}

	/// Types, functions and constants of `spaces` whose name without the namespace passes `matches`.
	func declarations(in spaces: Set<Space>, excluding excluded: String,
	                  matches: (Substring.UTF8View) -> Bool) -> [Declaration] {
		lock.withLock {
			var result: [Declaration] = []
			for (path, symbols) in files where path != excluded {
				for symbol in symbols where spaces.contains(Self.space(of: symbol)) {
					// Without allocating: this runs over every symbol on each completion.
					let name = symbol.name[...].utf8
					let short = name.lastIndex(of: UInt8(ascii: "\\")).map { name[name.index(after: $0)...] } ?? name
					if matches(short) { result.append(Declaration(path: path, symbol: symbol)) }
				}
			}
			return result
		}
	}

	static func space(of symbol: PHPSymbol) -> Space {
		switch symbol.kind {
		case .function: .function
		case .constant: .constant
		default: .type
		}
	}

	/// Whether `symbol` declares the fully qualified `name`.
	static func declares(_ symbol: PHPSymbol, _ name: String, in space: Space) -> Bool {
		Key(symbol) == Key(space, name)
	}

	/// Requires the lock.
	private func drop(_ path: String) {
		for symbol in files.removeValue(forKey: path) ?? [] {
			let key = Key(symbol)
			places[key]?.removeAll { $0.path == path }
			if places[key]?.isEmpty == true { places[key] = nil }
		}
	}
}
