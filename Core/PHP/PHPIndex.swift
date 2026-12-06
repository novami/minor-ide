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
	/// Paths declaring each name.
	private var paths: [Key: Set<String>] = [:]

	public init() {}

	/// Parses `source` and replaces what `path` declared before. Call off the main thread,
	/// and not concurrently for the same path (the older source could win).
	public func update(_ path: String, source: [UInt8]) {
		let symbols = PHPSymbolCollector.symbols(in: PHPParser.parse(source))
		lock.withLock {
			drop(path)
			files[path] = symbols
			for symbol in symbols { paths[Key(symbol), default: []].insert(path) }
		}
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

	/// Whether a class of the index has a `__call` or `__callStatic` that may pass the call on.
	/// The one of `Nette\SmartObject` may be left out for names that do not start with `on`, it only fails for them.
	func declaresForwardingCall(allowingSmartObject: Bool) -> Bool {
		lock.withLock {
			files.values.contains { symbols in
				symbols.contains { type in
					!(allowingSmartObject && type.name.lowercased() == "nette\\smartobject")
						&& type.members.contains { ["__call", "__callstatic"].contains($0.name.lowercased()) }
				}
			}
		}
	}

	public func symbols(in path: String) -> [PHPSymbol] {
		lock.withLock { files[path] ?? [] }
	}

	/// Declarations of a fully qualified name, ordered by path.
	public func declarations(of name: String, in space: Space) -> [Declaration] {
		let key = Key(space, name)
		return lock.withLock {
			(paths[key] ?? []).sorted().flatMap { path in
				(files[path] ?? []).filter { Key($0) == key }.map { Declaration(path: path, symbol: $0) }
			}
		}
	}

	/// Whether anything is declared inside the namespace.
	func hasNamespace(_ name: String) -> Bool {
		let prefix = name.lowercased() + "\\"
		return lock.withLock { paths.keys.contains { $0.name.lowercased().hasPrefix(prefix) } }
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
			paths[key]?.remove(path)
			if paths[key]?.isEmpty == true { paths[key] = nil }
		}
	}
}
