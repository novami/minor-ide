import Foundation

/// The class at a place of a style, page, component or script, with what finds its rules and usages.
struct LocalClass {
	let name: String
	let range: Range<Int>
	let definitions: LocalDefinitions
	/// Nil for a part of a name, as `btn-` of `btn-{$type}`.
	let usages: LocalUsages?
}

extension Project {
	/// The class at a byte offset of a file's current text, nil when there is something else.
	func cssClass(at offset: Int, of doc: FileDocument) -> LocalClass? {
		let rope = doc.text.rope
		guard let path = classPath(of: doc), rope.byteCount <= PHPIndexer.maxFileSize,
		      let (name, isStyle) = StyleIndex.name(at: offset, in: rope.bytes(in: 0..<rope.byteCount), path: path) else { return nil }
		let here = doc.url ?? url
		let definitions: LocalDefinitions = { [weak self] _, _ in
			// A rule leads to the usages of its class.
			if isStyle { return [NavigationTarget(url: here, bytes: name.range, in: rope)] }
			return await self?.classPlaces(name.part == .whole ? name.text : nil) { $0.definitions(of: name, from: path) } ?? []
		}
		let usages: LocalUsages = { [weak self] _, _ in
			await self?.classPlaces(name.text) { $0.usages(of: name.text, from: path) } ?? []
		}
		return LocalClass(name: name.text, range: name.range, definitions: definitions, usages: name.part == .whole ? usages : nil)
	}

	/// Completion that offers classes where one is written and asks `other` elsewhere.
	func classCompletion(for doc: FileDocument, else other: LocalCompletion?) -> LocalCompletion? {
		guard let path = classPath(of: doc), let kind = doc.text.language.flatMap(ClassNames.Kind.init(language:)) else { return other }
		return { [weak self] offset, rope in
			let start = max(0, offset - 4096), before = rope.bytes(in: start..<offset)
			guard let self, let (range, isBare) = ClassNames.written(at: before.count, in: before, kind: kind) else {
				return await other?(offset, rope) ?? CompletionList(.null)
			}
			let place = LSPRange(start: rope.position(ofByte: start + range.lowerBound, encoding: .utf16), end: rope.position(ofByte: offset, encoding: .utf16))
			let list = await searchClasses(nil) { index, _ in
				Self.webList(index.classes(from: path).map { found in
					let isPlain = found.name.utf8.allSatisfy { kind == .vue ? PHPCompletion.isWord($0) : StyleSheet.isName($0) }
					return WebItem(name: found.name, text: isBare && !isPlain ? "'" + found.name + "'" : nil, detail: LatteNavigation.name(found.path), kind: 7)
				}, at: place)
			}
			return list.items.isEmpty ? await other?(offset, rope) ?? list : list
		}
	}

	func classPath(of doc: FileDocument) -> String? {
		doc.url.flatMap { paths.relative($0.standardizedFileURL.path) }.flatMap { StyleIndex.isWanted($0) ? $0 : nil }
	}

	private func classPlaces(_ name: String?, _ find: @escaping @Sendable (StyleIndex) -> [StyleIndex.Place]) async -> [NavigationTarget] {
		let root = url
		return await searchClasses(name) { index, read in
			var texts: [String: Rope] = [:]
			return find(index).compactMap { place in
				let text = texts[place.path] ?? Rope(bytes: read(place.path) ?? [])
				texts[place.path] = text
				guard place.range.upperBound <= text.byteCount else { return nil }
				return NavigationTarget(url: root.appendingPathComponent(place.path), bytes: place.range, in: text)
			}
		}
	}

	func searchClasses<Result: Sendable>(_ name: String?, _ find: @escaping @Sendable (StyleIndex, (String) -> [UInt8]?) -> Result) async -> Result {
		await searchWebFiles { files, packages, read in find(StyleIndex(files: files, of: name, packages: packages, read: read), read) }
	}

	/// Styles, pages and scripts of the project and the folders with installed packages. Unsaved files count as they are in the editor.
	/// `asEdited`: the texts are as an editor would load them, so places in them can be changed.
	func searchWebFiles<Result: Sendable>(asEdited: Bool = false, _ find: @escaping @Sendable (_ files: [String], _ packages: [String], _ read: @escaping (String) -> [UInt8]?) -> Result) async -> Result {
		var open: [String: Rope] = [:]
		for other in FileDocument.all where other.isEdited {
			if let path = classPath(of: other) { open[path] = other.text.rope }
		}
		let paths = paths, root = url, unsaved = open
		await withCheckedContinuation { done in paths.whenReady { done.resume() } }
		return await Task.detached(priority: .userInitiated) {
			let tracked = paths.trackedFiles()
			// Styles of packages count when they are installed.
			let packages = tracked.filter { LatteNavigation.name($0) == "package.json" && StyleIndex.isOwn($0) }.map(LatteNavigation.folder).filter { folder in
				var isFolder: ObjCBool = false
				return FileManager.default.fileExists(atPath: root.appendingPathComponent(folder + "/node_modules").path, isDirectory: &isFolder) && isFolder.boolValue
			}
			let files = tracked.filter { (StyleIndex.isWanted($0) || ScriptPaths.isConfig($0)) && StyleIndex.isOwn($0) && paths.resolvesInside($0) }.sorted()
			let read: (String) -> [UInt8]? = { path in
				if let rope = unsaved[path] { return rope.bytes(in: 0..<rope.byteCount) }
				// Other files were checked above.
				guard StyleIndex.isOwn(path) || paths.resolvesInside(path) else { return nil }
				return BoundedRead.data(root.appendingPathComponent(path), limit: PHPIndexer.maxFileSize).map { asEdited ? Array(TextFile.load($0).text.utf8) : [UInt8]($0) }
			}
			return find(files, packages, read)
		}.value
	}
}
