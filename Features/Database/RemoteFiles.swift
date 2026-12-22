import AppKit

extension Notification.Name {
	/// Posted on the main thread when the state of a file of a server changed.
	static let remoteFilesDidChange = Notification.Name("MinorIDE.remoteFilesDidChange")
}

/// Files of servers edited in a project: opening one makes a local copy (`RemoteCopy`), saving
/// changes only that, and uploading sends it. Every write first makes sure that the server still
/// has what was read. When it does not, both versions are put together in a `RemoteReview`.
@MainActor
final class RemoteFiles {
	enum Activity: Equatable {
		case idle, working
		case uploaded(Date)
		case failed(String)
	}

	/// What is uploaded where.
	private struct Target {
		let server: RemoteServer
		let path: String
		let file: URL
		/// nil for a file of the project.
		let copy: RemoteCopy?
		var name: String { file.lastPathComponent }
	}

	private unowned let project: Project
	private var links: [UUID: (login: RemoteServer?, link: RemoteLink)] = [:]
	private var signingIn: [UUID: Task<RemoteLink, Error>] = [:]
	private var activities: [URL: Activity] = [:]

	init(project: Project) { self.project = project }

	func copy(of doc: FileDocument) -> RemoteCopy? { doc.url.flatMap(RemoteCopy.init(at:)) }

	/// The document has something the server does not, saved or not.
	func hasChanges(_ doc: FileDocument) -> Bool {
		guard let copy = copy(of: doc) else { return false }
		return doc.isEdited || copy.hasChanges
	}

	func activity(of url: URL) -> Activity { activities[url] ?? .idle }

	func server(_ id: UUID) -> RemoteServer? {
		SavedList.scopes(project).flatMap { Servers.store($0).load() }.first { $0.id == id }
	}

	/// The last editor of a document is gone. A copy with nothing to upload is not needed any more.
	func closed(_ doc: FileDocument) {
		guard let copy = copy(of: doc), doc.text.views.isEmpty, !hasChanges(doc), activity(of: copy.file) != .working else { return }
		activities[copy.file] = nil
		copy.remove()
	}

	private func set(_ activity: Activity, _ file: URL) {
		activities[file] = activity
		NotificationCenter.default.post(name: .remoteFilesDidChange, object: nil)
	}

	/// The connection of a server: the one of the Server section, else one kept here.
	func link(for server: RemoteServer) async throws -> RemoteLink {
		if let open = project.serverBrowser.openLink(of: server.id) { return open }
		let login = ServerConnector.login(of: server, project: project)
		if let kept = links[server.id], kept.link.isRunning, kept.login == login { return kept.link }
		if let running = signingIn[server.id] { return try await running.value }
		let project = project
		let task = Task { try await ServerConnector.open(server, password: nil, project: project) }
		signingIn[server.id] = task
		defer { signingIn[server.id] = nil }
		let link = try await task.value
		links[server.id] = (login, link)
		return link
	}

	// MARK: Opening

	/// Opens a file of the server for editing. A copy with changes not uploaded yet is shown as it is.
	func edit(_ path: String, on server: RemoteServer, over window: NSWindow) {
		let copy = RemoteCopy(server: server.id, path: path, project: project.url.path)
		func isPending() -> Bool { FileDocument.document(for: copy.file)?.isEdited == true || copy.hasChanges }
		let show = { [project] in (NSApp.delegate as? AppDelegate)?.open(copy.file, from: project) }
		if isPending() || activity(of: copy.file) == .working { return show() ?? () }
		Task {
			do {
				let reading = try await link(for: server).read(path)
				guard case .content(let data) = reading, Self.text(data) != nil else {
					return Self.tell(Strings.server.notComparable(name: (path as NSString).lastPathComponent), over: window)
				}
				// Changed here while it was read.
				if !isPending() {
					try copy.store(data)
					activities[copy.file] = nil
					FileDocument.document(for: copy.file)?.checkDisk()
				}
				show()
			} catch is CancellationError {
			} catch {
				Self.tell(error.localizedDescription, over: window)
			}
		}
	}

	/// Gives up the changes and reads the file from the server again.
	func reload(_ doc: FileDocument, over window: NSWindow) {
		guard let copy = copy(of: doc), activity(of: copy.file) != .working else { return }
		Task {
			if hasChanges(doc) {
				guard await Self.ask(Strings.server.discardQuestion(name: copy.file.lastPathComponent), detail: Strings.server.discardInfo,
				                     button: Strings.server.discardMine, over: window) else { return }
			}
			await working(on: copy.file, over: window) {
				guard case .content(let data) = try await self.read(copy.path, copy.server), Self.text(data) != nil else {
					throw DatabaseError(Strings.server.notComparable(name: copy.file.lastPathComponent))
				}
				try self.take(data, copy)
				return false
			}
		}
	}

	private func read(_ path: String, _ id: UUID) async throws -> RemoteLink.Reading {
		guard let server = server(id) else { throw DatabaseError(Strings.server.serverRemoved) }
		return try await link(for: server).read(path)
	}

	/// The server's version replaces the local one, which stays in Local History.
	private func take(_ data: Data, _ copy: RemoteCopy) throws {
		if let doc = FileDocument.document(for: copy.file), doc.isEdited { try doc.write(to: copy.file) }
		try copy.store(data)
		FileDocument.document(for: copy.file)?.reload()
	}

	// MARK: Uploading

	/// Uploads the copy. True when the server has everything the document has.
	@discardableResult
	func upload(_ doc: FileDocument, in window: DocumentWindow) async -> Bool {
		guard let copy = copy(of: doc) else { return false }
		return await send(doc, copy, in: window, reviewFirst: false)
	}

	/// Shows the copy next to the server's version, from where it can be uploaded.
	func compare(_ doc: FileDocument, in window: DocumentWindow) {
		guard let copy = copy(of: doc) else { return }
		Task { await send(doc, copy, in: window, reviewFirst: true) }
	}

	private func send(_ doc: FileDocument, _ copy: RemoteCopy, in window: DocumentWindow, reviewFirst: Bool) async -> Bool {
		guard project.isTrusted, activity(of: copy.file) != .working, !doc.isEdited || window.write(doc, to: copy.file) else { return false }
		guard let server = server(copy.server) else {
			set(.failed(Strings.server.serverRemoved), copy.file)
			return false
		}
		if !reviewFirst {
			guard copy.hasChanges else { return true }
			if server.production {
				guard await Self.ask(Strings.server.replaceRemoteQuestion(name: copy.file.lastPathComponent), detail: Strings.server.productionWrites,
				                     button: Strings.server.upload, over: window.window) else { return false }
			}
		}
		let target = Target(server: server, path: copy.path, file: copy.file, copy: copy)
		return await working(on: copy.file, over: window.window) {
			try await self.run(target, base: copy.base, reviewFirst: reviewFirst, over: window.window)
		}
	}

	/// Uploads a file of the project to its place on the open server. What differs there is shown first.
	func uploadLocal(_ file: URL, over window: NSWindow) {
		guard project.isTrusted, activity(of: file) != .working else { return }
		guard let (server, path) = project.serverBrowser.remote(of: file) else {
			return Self.tell(Strings.server.openServerFirst, over: window)
		}
		if let doc = FileDocument.document(for: file), doc.isEdited, !doc.autoSave() {
			return Self.tell(Strings.server.saveFirst(name: file.lastPathComponent), over: window)
		}
		let target = Target(server: server, path: path, file: file, copy: nil)
		Task {
			let done = await working(on: file, over: window) {
				try await self.run(target, base: nil, reviewFirst: true, over: window)
			}
			if done { Self.tell(Strings.server.uploadedTo(server: server.name, name: file.lastPathComponent), over: window) }
		}
	}

	/// Uploads one of several files (`UploadFilesSheet`), without a question while the server has
	/// `base` (nil: no such file). False when the user kept the server's version.
	func send(_ file: URL, to path: String, on server: RemoteServer, base: Data?, reviewFirst: Bool, over window: NSWindow) async throws -> Bool {
		guard project.isTrusted, activity(of: file) != .working else { throw CancellationError() }
		if let doc = FileDocument.document(for: file), doc.isEdited, !doc.autoSave() {
			throw DatabaseError(Strings.server.saveFirst(name: file.lastPathComponent))
		}
		set(.working, file)
		defer { set(.idle, file) }
		return try await run(Target(server: server, path: path, file: file, copy: nil), base: base, reviewFirst: reviewFirst, over: window)
	}

	/// Runs one action on a file at a time and shows how it ended.
	@discardableResult
	private func working(on file: URL, over window: NSWindow, _ action: @escaping () async throws -> Bool) async -> Bool {
		set(.working, file)
		do {
			let uploaded = try await action()
			set(uploaded ? .uploaded(Date()) : .idle, file)
			return uploaded
		} catch is CancellationError {
			set(.idle, file)
		} catch {
			set(.failed(error.localizedDescription), file)
			Self.tell(Strings.server.uploadStopped(name: file.lastPathComponent), detail: error.localizedDescription, over: window)
		}
		return false
	}

	/// Writes the file while the server has `base` (nil is not known). Otherwise, and first with
	/// `reviewFirst`, the user decides over a comparison, as many times as the server changes meanwhile.
	private func run(_ target: Target, base: Data?, reviewFirst: Bool, over window: NSWindow) async throws -> Bool {
		var expected = base, skipsWrite = reviewFirst, rounds = 0
		while true {
			guard let mine = BoundedRead.data(target.file, limit: 256 << 20) else { throw CocoaError(.fileReadUnknown) }
			let link = try await link(for: target.server)
			if !skipsWrite {
				switch await link.write(target.path, mine, expecting: expected) {
				case .written:
					try target.copy?.setBase(mine)
					return true
				case .failed(let words): throw DatabaseError(words.isEmpty ? Strings.database.connectionTimedOut : words)
				case .changed: rounds += 1
				}
			}
			skipsWrite = false
			switch await link.read(target.path, limit: 256 << 20) {
			case .failed: throw DatabaseError(Strings.server.notComparable(name: target.name))
			case .missing:
				let question = base == nil && rounds == 0 ? Strings.server.createQuestion(name: target.name) : Strings.server.deletedQuestion(name: target.name)
				guard await Self.ask(question, detail: target.server.production ? Strings.server.productionWrites : target.path,
				                     button: Strings.server.upload, over: window) else { return false }
				expected = nil
			case .content(let theirs):
				if theirs == mine {
					try target.copy?.setBase(mine)
					return true
				}
				guard try await settle(target, mine: mine, theirs: theirs, base: expected, rounds: rounds, over: window) else { return false }
				expected = theirs
			}
		}
	}

	/// Lets the user decide between two versions. True to upload what the file has then.
	private func settle(_ target: Target, mine: Data, theirs: Data, base: Data?, rounds: Int, over window: NSWindow) async throws -> Bool {
		guard let mineText = Self.text(mine), let theirText = Self.text(theirs) else {
			let question = rounds > 0 ? Strings.server.changedBinaryQuestion(name: target.name) : Strings.server.replaceRemoteQuestion(name: target.name)
			guard await Self.ask(question, detail: target.server.production ? Strings.server.productionWrites : nil,
			                     button: Strings.common.replace, over: window) else { return false }
			try accept(theirs, target)
			return true
		}
		let baseText = base.flatMap(Self.text)
		let merged = await Task.detached {
			baseText.map { ThreeWayMerge.merge(base: $0, mine: mineText, theirs: theirText) } ?? .init(text: mineText, conflicts: [])
		}.value
		let review = RemoteReview(name: target.name, server: target.server, mine: mineText, theirs: theirText, merged: merged,
		                          message: rounds > 1 ? .changedAgain : base != nil && base != theirs ? .changed : .plain, canDiscard: target.copy != nil)
		switch await review.present(over: window) {
		case .cancel: return false
		case .discard:
			if let copy = target.copy { try take(theirs, copy) }
			return false
		case .upload(let text):
			try put(text, into: target.file, after: mineText)
			try accept(theirs, target)
			return true
		}
	}

	/// The user has seen this version of the server and replaces it. It stays in Local History.
	private func accept(_ theirs: Data, _ target: Target) throws {
		try? FileDocument.history?.record(theirs, for: target.file.standardizedFileURL.path)
		try target.copy?.setBase(theirs)
	}

	/// Saves the text agreed on. What was typed into the document meanwhile (`before` is the text
	/// the comparison started from) is kept.
	private func put(_ text: String, into file: URL, after before: String) throws {
		guard let doc = FileDocument.document(for: file), !doc.text.views.isEmpty else {
			try FileDocument.replace(in: file) { $0.string == text ? [] : [(0..<$0.byteCount, text)] }
			return
		}
		let result = ThreeWayMerge.merge(base: before, mine: doc.text.rope.string, theirs: text).text
		guard TextFile.firstUnencodable(result, charset: doc.format.charset) == nil else {
			throw CocoaError(.fileWriteInapplicableStringEncoding, userInfo: [NSURLErrorKey: file])
		}
		doc.replaceText(result)
		if doc.isEdited { try doc.write(to: file) }
	}

	// MARK: Alerts

	/// The text of a file, nil when it is binary or does not decode cleanly.
	private static func text(_ data: Data) -> String? {
		guard !TextFile.looksBinary(data.prefix(8192)) else { return nil }
		let loaded = TextFile.load(data)
		return loaded.isLossy ? nil : loaded.text
	}

	private static func tell(_ text: String, detail: String = "", over window: NSWindow) {
		let alert = NSAlert()
		alert.messageText = text
		alert.informativeText = detail
		alert.beginSheetModal(for: window)
	}

	/// Return cancels, nothing is overwritten by accident.
	static func ask(_ question: String, detail: String?, button: String, over window: NSWindow) async -> Bool {
		let alert = NSAlert()
		alert.messageText = question
		alert.informativeText = detail ?? ""
		alert.addButton(withTitle: button).keyEquivalent = ""
		alert.addButton(withTitle: Strings.common.cancel).keyEquivalent = "\r"
		return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
	}
}
