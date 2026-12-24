import Foundation

/// The services of the project's Nette application, read again when a configuration or the compiled
/// container changes.
actor NetteServiceCache {
	private struct Stamp: Equatable {
		var path: String
		var date: Date?
	}

	private var stamps: [Stamp] = []
	private var services: NetteServices?

	/// Nil in a project without services. `files` are the paths of the project, as the index lists them.
	func services(files: [String], root: URL, index: PHPIndex) -> NetteServices? {
		let configs = files.filter(PHPReading.isNEON).map { Stamp(path: $0, date: Self.date(root.appendingPathComponent($0))) }
		guard !configs.isEmpty else { return nil }
		let container = Self.container(for: configs.map(\.path), root: root)
		let now = configs + (container.map { [Stamp(path: $0.path, date: Self.date($0))] } ?? [])
		if now != stamps {
			stamps = now
			let compiled = container.flatMap { file in
				BoundedRead.data(file, limit: PHPIndexer.maxFileSize).map { (source: [UInt8]($0), date: Self.date(file) ?? .distantPast) }
			}
			let read = configs.compactMap { stamp in
				BoundedRead.data(root.appendingPathComponent(stamp.path), limit: PHPIndexer.maxFileSize).map { (path: stamp.path, source: [UInt8]($0), date: stamp.date) }
			}
			services = NetteServices(container: compiled, configs: read, index: index)
		}
		return services?.services.isEmpty == false ? services : nil
	}

	static func date(_ file: URL) -> Date? {
		// Read again every time, a URL would remember the first answer.
		(try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
	}

	/// The container compiled last, there is one for every environment.
	private static func container(for configs: [String], root: URL) -> URL? {
		let folders = Set(configs.flatMap(NetteServices.containerFolders)).map(root.appendingPathComponent)
		let found = folders.flatMap { folder in
			((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
				.filter { $0.hasPrefix("Container_") && $0.hasSuffix(".php") }.map(folder.appendingPathComponent)
		}
		return found.compactMap { file in date(file).map { (file, $0) } }.max { $0.1 < $1.1 }?.0
	}
}

extension Project {
	/// The services of the application, nil without any. The index has to be running.
	func netteServices() async -> NetteServices? {
		guard let indexer = php else { return nil }
		return await Self.services(from: netteServiceCache, indexer, url)
	}

	nonisolated static func services(from cache: NetteServiceCache, _ indexer: PHPIndexer, _ root: URL) async -> NetteServices? {
		let files = await withCheckedContinuation { done in indexer.referencingFiles { done.resume(returning: $0) } }
		return await cache.services(files: files, root: root, index: indexer.index)
	}

	/// The place where a service is written, else its class.
	func target(of service: NetteServices.Service) -> (file: URL, range: Range<Int>)? {
		func url(_ path: String) -> URL { path.hasPrefix("/") ? URL(fileURLWithPath: path) : self.url.appendingPathComponent(path) }
		if let place = service.place { return (url(place.path), place.range) }
		return service.type.flatMap { php?.index.declarations(of: $0, in: .type).first }.map {
			(url($0.path), Int($0.symbol.nameRange.lowerBound)..<Int($0.symbol.nameRange.upperBound))
		}
	}

	/// Jump from the name of a service: `@mailer` in NEON, `getService('mailer')` in PHP.
	func serviceDefinition(at offset: Int, in rope: Rope, isNEON: Bool) async -> [NavigationTarget] {
		let source = rope.bytes(in: 0..<rope.byteCount)
		guard let name = NetteServices.name(at: offset, in: source, isNEON: isNEON), let service = await netteServices()?.service(named: name),
		      let target = target(of: service), let data = BoundedRead.data(target.file, limit: PHPIndexer.maxFileSize),
		      target.range.upperBound <= data.count else { return [] }
		return [NavigationTarget(url: target.file, bytes: target.range, in: Rope(bytes: [UInt8](data)))]
	}

	/// The names of services after `@` in a NEON file.
	func serviceCompletion(for doc: FileDocument) -> LocalCompletion? {
		guard php != nil, let name = doc.url?.lastPathComponent, PHPReading.isNEON(name) else { return nil }
		return { [weak self] offset, rope in
			var start = offset
			while start > 0, PHPCompletion.isWord(rope.byte(at: start - 1)) || rope.byte(at: start - 1) == UInt8(ascii: ".") { start -= 1 }
			guard start > 0, rope.byte(at: start - 1) == UInt8(ascii: "@"), let services = await self?.netteServices() else { return CompletionList(.null) }
			// The part up to the last dot is written already.
			let written = rope.string(in: start..<offset)
			let prefix = written.lastIndex(of: ".").map { String(written[...$0]) } ?? ""
			return Self.list(services.services.filter { $0.isNamed && $0.name.hasPrefix(prefix) }, dropping: prefix.count)
		}
	}

	static func list(_ services: [NetteServices.Service], dropping count: Int = 0) -> CompletionList {
		let items = services.sorted { $0.name < $1.name }.enumerated().map { number, service -> JSONValue in
			let name = String(service.name.dropFirst(count))
			var json: [String: JSONValue] = [
				"label": .string(name), "filterText": .string(name), "insertText": .string(name),
				"sortText": .string(String(100_000 + number)), "kind": .number(6),
			]
			if let type = service.type { json["detail"] = .string(type) }
			return .object(json)
		}
		return CompletionList(["isIncomplete": .bool(false), "items": .array(items)])
	}
}
