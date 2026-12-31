import Foundation
@testable import MinorIDE

/// Collects what a debug session tells.
final class DebugEvents: @unchecked Sendable {
	private let lock = NSLock()
	private var list: [DebugEvent] = []
	private var stops = 0
	func add(_ event: DebugEvent) { lock.withLock { list.append(event) } }
	var output: String { lock.withLock { list }.map(\.written).joined() }
	/// The next stop: its thread and reason.
	func stop() async -> (thread: Int, reason: String, message: String?)? {
		for _ in 0..<1500 {
			let found: (Int, String, String?)? = lock.withLock {
				let all = list.compactMap { event -> (Int, String, String?)? in if case .stopped(let thread, let reason, let message) = event { (thread, reason, message) } else { nil } }
				guard all.count > stops else { return nil }
				stops += 1
				return all[stops - 1]
			}
			if let found { return found }
			try? await Task.sleep(for: .milliseconds(10))
		}
		return nil
	}
	func wait(_ match: @escaping (DebugEvent) -> Bool) async -> Bool {
		for _ in 0..<1500 {
			if lock.withLock({ list.contains(where: match) }) { return true }
			try? await Task.sleep(for: .milliseconds(10))
		}
		return false
	}
}

extension DebugEvent {
	/// What the event adds to the output.
	var written: String {
		switch self {
		case .output(let text): text
		case .note(let text): text + "\n"
		default: ""
		}
	}
}
