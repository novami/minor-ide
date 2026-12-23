import CoreServices
import Foundation

/// FSEvents on a set of folders (recursively), reporting changed paths on the main queue.
@MainActor
final class FileWatcher {
	private var stream: FSEventStreamRef?

	/// What the stream calls. It belongs to the stream, so a late event never meets freed memory.
	private final class Target {
		let handler: ([String]) -> Void
		init(_ handler: @escaping ([String]) -> Void) { self.handler = handler }
	}

	init?(paths: [String], latency: Double = 0.3, handler: @escaping ([String]) -> Void) {
		guard !paths.isEmpty else { return nil }
		let target = Target(handler)
		var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(target).toOpaque(), retain: { info in
			info.map { UnsafeRawPointer(Unmanaged<Target>.fromOpaque($0).retain().toOpaque()) }
		}, release: { info in
			info.map { Unmanaged<Target>.fromOpaque($0).release() }
		}, copyDescription: nil)
		let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
			guard let info else { return }
			let target = Unmanaged<Target>.fromOpaque(info).takeUnretainedValue()
			let list = (Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as? [String]) ?? []
			// A folder to be read again as a whole may come with a slash at its end.
			let clean = list.prefix(count).map { $0.count > 1 && $0.hasSuffix("/") ? String($0.dropLast()) : $0 }
			MainActor.assumeIsolated { target.handler(clean) }
		}
		let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
		guard let stream = FSEventStreamCreate(nil, callback, &context, paths as CFArray,
		                                       FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags) else { return nil }
		FSEventStreamSetDispatchQueue(stream, .main)
		FSEventStreamStart(stream)
		self.stream = stream
	}

	isolated deinit { stop() }

	func stop() {
		guard let stream else { return }
		FSEventStreamStop(stream)
		FSEventStreamInvalidate(stream)
		FSEventStreamRelease(stream)
		self.stream = nil
	}
}
