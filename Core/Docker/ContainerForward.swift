import Foundation
import os

/// What leads to a database server instead of a direct connection: a Unix socket in a private folder.
nonisolated protocol DatabaseTunnel: AnyObject, Sendable {
	var socketPath: String { get }
	var isRunning: Bool { get }
	/// Why the last connection did not reach the server, for the user.
	var failure: String? { get }
	func close()
}

nonisolated extension SSHForward: DatabaseTunnel {
	var failure: String? { channelFailure.map { Strings.database.tunnelFailed(reason: $0) } }
}

/// Reaches a server inside a Docker container whose port is not published. Every connection to the
/// socket is one `docker exec`, which passes it on with what the container has: `bash` or `nc`.
nonisolated final class ContainerForward: DatabaseTunnel {
	/// The host and port are arguments, never part of the script. Either side closing ends both copies.
	/// The copies have to be waited for: one left behind would go to the first process of the container, and
	/// PostgreSQL there takes a killed one for its own that crashed and restarts. `dd` passes on at once what
	/// it reads, `cat` of BusyBox may wait for more.
	private static let script = #"""
	if command -v bash >/dev/null 2>&1; then
	exec bash -c 'exec 3<>"/dev/tcp/$1/$2" || exit 1
	exec 4<&0
	dd bs=65536 <&3 2>/dev/null & a=$!
	dd bs=65536 <&4 >&3 2>/dev/null & b=$!
	wait -n
	kill "$a" "$b" 2>/dev/null
	wait' bridge "$1" "$2"
	fi
	command -v nc >/dev/null 2>&1 && exec nc "$1" "$2"
	echo "bash or nc is needed in the container" >&2
	exit 127
	"""#
	/// How long a closing connection has to say goodbye.
	private static let linger = 0.5

	private struct State {
		var isClosed = false
		var running: [ObjectIdentifier: Process] = [:]
		var errors = ""
	}

	let socketPath: String
	private let folder: String
	private let source: any DispatchSourceRead
	private let state = OSAllocatedUnfairLock(uncheckedState: State())

	/// A name as Docker allows it.
	static func isName(_ name: String) -> Bool { name.wholeMatch(of: #/[A-Za-z0-9][A-Za-z0-9_.\-]*/#) != nil }

	/// Listens at once, whether the container runs shows with the first connection.
	init(container: String, host: String, port: Int, docker: String, environment: [String: String]) throws {
		guard Self.isName(container), host.wholeMatch(of: #/[A-Za-z0-9_:][A-Za-z0-9_.:\-]*/#) != nil, (1...65535).contains(port) else {
			throw DatabaseError(Strings.database.connectionFailed(reason: container + " " + host))
		}
		func fail() -> DatabaseError { DatabaseError(Strings.database.connectionFailed(reason: String(cString: strerror(errno)))) }
		guard let folder = TemporaryFiles.makeFolder() else { throw fail() }
		(self.folder, socketPath) = (folder, folder + "/s")
		let listener = socket(AF_UNIX, SOCK_STREAM, 0)
		var address = sockaddr_un()
		address.sun_family = sa_family_t(AF_UNIX)
		let path = Array(socketPath.utf8)
		func give(up error: DatabaseError) -> DatabaseError {
			if listener >= 0 { Darwin.close(listener) }
			try? FileManager.default.removeItem(atPath: folder)
			return error
		}
		guard listener >= 0, path.count < MemoryLayout.size(ofValue: address.sun_path) else { throw give(up: fail()) }
		withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path) }
		_ = fcntl(listener, F_SETFD, FD_CLOEXEC)
		_ = fcntl(listener, F_SETFL, O_NONBLOCK)
		let bound = withUnsafePointer(to: &address) { pointer in
			pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
		}
		guard bound == 0, listen(listener, 16) == 0 else { throw give(up: fail()) }
		source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: DispatchQueue(label: "cz.novami.minor.ide.container"))
		source.setCancelHandler { Darwin.close(listener) }
		let arguments = ["exec", "-i", container, "sh", "-c", Self.script, "bridge", host, String(port)]
		source.setEventHandler { [weak self] in
			while true {
				let connection = accept(listener, nil, nil)
				guard connection >= 0 else { return }
				self?.pass(connection, docker, arguments, environment)
			}
		}
		source.resume()
	}

	deinit { close() }

	var isRunning: Bool { state.withLock { !$0.isClosed } }

	var failure: String? {
		let said = state.withLock { $0.errors }.split(whereSeparator: \.isNewline).suffix(2).joined(separator: "\n")
		return said.isEmpty ? nil : Strings.database.containerFailed(reason: said)
	}

	/// The process reads and writes the connection itself.
	private func pass(_ connection: Int32, _ docker: String, _ arguments: [String], _ environment: [String: String]) {
		_ = fcntl(connection, F_SETFD, FD_CLOEXEC)
		_ = fcntl(connection, F_SETFL, 0)
		let handle = FileHandle(fileDescriptor: connection, closeOnDealloc: false), errors = Pipe(), process = Process()
		defer { Darwin.close(connection) }
		process.executableURL = URL(fileURLWithPath: docker)
		process.arguments = arguments
		process.environment = environment
		(process.standardInput, process.standardOutput, process.standardError) = (handle, handle, errors)
		let id = ObjectIdentifier(process)
		process.terminationHandler = { [weak self] _ in self?.state.withLock { $0.running[id] = nil } }
		let isOpen = state.withLock { state in
			guard !state.isClosed else { return false }
			state.errors = ""
			state.running[id] = process
			return true
		}
		guard isOpen else { return }
		do { try process.run() } catch {
			return state.withLock { ($0.running[id], $0.errors) = (nil, error.localizedDescription) }
		}
		Thread.detachNewThread { [weak self] in
			while true {
				let data = errors.fileHandleForReading.availableData
				if data.isEmpty { return }
				self?.state.withLock { $0.errors = String(($0.errors + String(decoding: data, as: UTF8.self)).suffix(2000)) }
			}
		}
	}

	func close() {
		let running = state.withLock { state in
			guard !state.isClosed else { return [Process]() }
			state.isClosed = true
			return Array(state.running.values)
		}
		source.cancel()
		try? FileManager.default.removeItem(atPath: folder)
		guard !running.isEmpty else { return }
		// The bridge in the container ends when `docker` closes its input.
		DispatchQueue.global().asyncAfter(deadline: .now() + Self.linger) {
			for process in running where process.isRunning { process.terminate() }
		}
	}
}
