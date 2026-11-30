import Foundation
import os

/// An error a database server reports; the connection stays usable unless `isFatal`.
nonisolated protocol ServerReplyError: Error {
	var message: String { get }
	/// The statement was stopped on request.
	var isInterruption: Bool { get }
	var isFatal: Bool { get }
}

/// Runs the work of a server session one after another and stops it on request.
nonisolated final class SessionQueue: Sendable {
	/// How long a stopped statement may take to end before the connection is dropped.
	private static let stopTimeout = DispatchTimeInterval.seconds(5)

	private struct State {
		/// `cancel` raises it; work started before then stops.
		var generation = 0
		/// The generation the running work started in; nil while idle.
		var active: Int?
		var closed = false
		/// The last queued work, which the next one waits for.
		var tail: Task<Void, Never>?
		/// A request to stop on its way; it must not hit the statement after.
		var stop: Task<Void, Never>?
	}

	private let state = OSAllocatedUnfairLock(initialState: State())
	/// Asks the server to stop the running statement, over a connection of its own.
	private let interrupt: @Sendable () async throws -> Void
	/// Drops the connection.
	private let drop: @Sendable () -> Void
	/// Closes an idle connection politely.
	private let quit: @Sendable () -> Void

	init(interrupt: @escaping @Sendable () async throws -> Void, drop: @escaping @Sendable () -> Void,
	     quit: @escaping @Sendable () -> Void) {
		self.interrupt = interrupt
		self.drop = drop
		self.quit = quit
	}

	var isOpen: Bool { state.withLock { !$0.closed } }

	/// To be passed as `since` to `perform`.
	var generation: Int { state.withLock { $0.generation } }

	/// Whether the running work has to stop.
	var isCancelled: Bool { state.withLock { $0.closed || $0.generation != $0.active } }

	func cancel() {
		state.withLock { state in
			let running = state.active == state.generation && !state.closed
			state.generation += 1
			// Stored under the same lock, so the next statement cannot start unaware of it.
			if running, let target = state.active { state.stop = stop(generation: target) }
		}
	}

	/// Stops the statement of the work started in `generation`.
	private func stop(generation target: Int) -> Task<Void, Never> {
		Task.detached { [interrupt, drop, weak self] in
			// Drops the connection if the statement does not end.
			let timer = DispatchWorkItem {
				guard let self, self.state.withLock({ $0.active == target }) else { return }
				drop()
			}
			DispatchQueue.global().asyncAfter(deadline: .now() + Self.stopTimeout, execute: timer)
			do { try await interrupt() } catch { drop() }
		}
	}

	func close() {
		let (wasOpen, idle) = state.withLock { state in
			defer {
				state.closed = true
				state.generation += 1
			}
			return (!state.closed, state.active == nil)
		}
		guard wasOpen else { return }
		// An open transaction is rolled back by the server.
		if idle { quit() } else { drop() }
	}

	/// Runs `work` after the work queued before it. `since`: the generation `cancel` has to leave
	/// alone for the work to start; nil for work a `cancel` stops only while it runs.
	func perform<T: Sendable>(since: Int? = nil, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
		let task: Task<T, Error> = state.withLock { state in
			let previous = state.tail
			let task = Task.detached { () throws -> T in
				await previous?.value
				await self.state.withLock { $0.stop }?.value
				self.state.withLock { $0.active = since ?? $0.generation }
				defer { self.state.withLock { $0.active = nil } }
				guard !self.isCancelled else { throw CancellationError() }
				do {
					let value = try await work()
					guard !self.isCancelled else { throw CancellationError() }
					return value
				} catch let error as ServerReplyError {
					let cancelled = self.isCancelled
					if error.isFatal { self.close() }
					if error.isInterruption && cancelled { throw CancellationError() }
					throw Self.readable(error)
				} catch is CancellationError {
					throw CancellationError()
				} catch let error as DatabaseError {
					throw error
				} catch {
					// The place in the protocol is lost.
					let cancelled = self.isCancelled
					self.close()
					throw cancelled ? CancellationError() : Self.readable(error)
				}
			}
			state.tail = Task { _ = await task.result }
			return task
		}
		return try await task.value
	}

	/// What the user is told; a server's own words stay as they are.
	static func readable(_ error: Error) -> Error {
		switch error {
		case is DatabaseError, is CancellationError, is CocoaError: error
		case let error as ServerReplyError: DatabaseError(error.message)
		case is ProtocolViolation: DatabaseError(Strings.database.protocolError)
		default: DatabaseError(Strings.database.connectionLost(reason: error.localizedDescription))
		}
	}
}
