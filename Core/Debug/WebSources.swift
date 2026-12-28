import Foundation

/// Finds the file of a project behind the address of a running script. Nothing says which folder a web server shows,
/// so the end of the path decides: `/src/main.ts` is `frontend/src/main.ts`. Node names whole paths.
nonisolated struct WebSources: Sendable {
	static let extensions: Set<String> = ["js", "mjs", "cjs", "jsx", "ts", "mts", "cts", "tsx", "vue"]
	/// Scripts that run as they are written.
	private static let plain: Set<String> = ["js", "mjs", "cjs"]
	/// Packages, and what tools add to a page.
	private static let packages = ["/node_modules/"], added = ["/@vite/", "/@id/", "/__"]

	private let root: URL
	private let isNode: Bool
	/// Of a container.
	private let mappings: [PathMapping]
	/// By name, the paths in the project.
	private let files: [String: [String]]

	init(root: URL, files: [String], isNode: Bool = false, mappings: [PathMapping] = []) {
		(self.root, self.isNode, self.mappings) = (root, isNode, mappings)
		let own = files.filter { Self.extensions.contains(($0 as NSString).pathExtension.lowercased()) && !("/" + $0).contains("/node_modules/") }
		self.files = Dictionary(grouping: own) { ($0 as NSString).lastPathComponent }
	}

	private var foreign: [String] { isNode ? Self.packages : Self.packages + Self.added }

	/// Patterns of scripts that steps do not go into.
	var skipped: [String] { foreign + (isNode ? ["^node:", #"/minor-\w+/inside\.cjs$"#] : ["^chrome-extension:"]) }

	/// Whether it is the script that MinorIDE put into the program.
	func isHelper(_ address: String) -> Bool { isNode && address.contains(#/\/minor-\w+\/inside\.cjs$/#) }

	func isForeign(_ address: String) -> Bool { foreign.contains(where: address.contains) || address.hasPrefix("chrome-extension:") }

	/// Whether a script without a source map is the file itself, not something made from it. Node only blanks out the types.
	func isPlain(_ file: URL) -> Bool { isNode || Self.plain.contains(file.pathExtension.lowercased()) }

	/// The file with a whole path of this Mac or the container, also one that Git ignores.
	func place(of address: String) -> URL? {
		guard isNode, address.hasPrefix("file:///"), let path = URL(string: address)?.path(percentEncoded: false) else { return nil }
		let local = PathMapping.local(path, mappings), base = DelveSession.realPath(root).path
		// Node resolves symbolic links.
		for start in [root.path, base] where local.hasPrefix(start + "/") && !local.contains("/../") { return root.appendingPathComponent(String(local.dropFirst(start.count + 1))) }
		return nil
	}

	func file(for address: String) -> URL? {
		guard !address.isEmpty, !isForeign(address) else { return nil }
		if let place = place(of: address) { return place }
		var path = address.prefix { $0 != "?" && $0 != "#" }
		if let scheme = path.range(of: "://") {
			// `webpack://name/./src/a.ts` too.
			let rest = path[scheme.upperBound...]
			guard let slash = rest.firstIndex(of: "/") else { return nil }
			path = rest[slash...]
		} else if path.contains(":") {
			return nil
		}
		let decoded = String(path).removingPercentEncoding ?? String(path)
		// A whole path on this Mac, as Vite gives after `/@fs`.
		let whole = decoded.hasPrefix("/@fs/") ? String(decoded.dropFirst(4)) : decoded
		if whole.hasPrefix(root.path + "/"), !whole.contains("/../") {
			let inside = String(whole.dropFirst(root.path.count + 1))
			return files[(inside as NSString).lastPathComponent]?.contains(inside) == true ? root.appendingPathComponent(inside) : nil
		}
		var parts = decoded.split(separator: "/").filter { $0 != "." && $0 != "@fs" }.map(String.init)
		guard !parts.contains(".."), let name = parts.last, let found = files[name] else { return nil }
		// The start may be a folder of the server or of a container. The name alone says too little, unless the address has nothing else.
		let isShort = parts.count == 1
		while isShort || parts.count > 1 {
			let end = parts.joined(separator: "/"), same = found.filter { $0 == end || $0.hasSuffix("/" + end) }
			if let best = same.min(by: { ($0.utf8.count, $0) < ($1.utf8.count, $1) }) { return root.appendingPathComponent(best) }
			if isShort { break }
			parts.removeFirst()
		}
		return nil
	}

	/// The address of a source that a script's map names.
	static func address(of source: String, in script: String) -> String {
		if source.contains("://") { return source }
		return URL(string: source.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? source, relativeTo: URL(string: script))?.absoluteString ?? source
	}
}
