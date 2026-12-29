import Foundation

/// A program on a pseudo-terminal. Output is read on a background queue and handed to the
/// main thread in batches, and the reading pauses while the main thread is behind, so a program
/// that prints without end cannot freeze the app or fill the memory.
nonisolated final class TerminalProcess: @unchecked Sendable {
	let pid: pid_t
	private let ptyFD: Int32
	private let io = DispatchQueue(label: "terminal.io", qos: .userInitiated)
	private let output = DispatchQueue(label: "terminal.write")
	private let reader: DispatchSourceRead
	private let watcher: DispatchSourceProcess
	private let lock = NSLock()
	private var pending: [UInt8] = []
	private var scheduled = false
	private var paused = false
	private var finished = false
	private var closed = false
	private let onOutput: @Sendable ([UInt8]) -> Void
	private let onExit: @Sendable (Int32?) -> Void

	private static let pauseAbove = 1 << 20
	private static let batch = 1 << 18

	/// Starts the program or returns nil with `errno` set. The callbacks run on the main thread,
	/// the exit one after all output.
	init?(executable: String, arguments: [String], environment: [String], directory: String?,
	      size: (cols: Int, rows: Int), onOutput: @escaping @Sendable ([UInt8]) -> Void,
	      onExit: @escaping @Sendable (Int32?) -> Void) {
		var window = winsize(ws_row: UInt16(size.rows), ws_col: UInt16(size.cols), ws_xpixel: 0, ws_ypixel: 0)
		var fd: Int32 = 0
		// Everything the child needs is made before the fork, which only resets signals and executes.
		let argv = Self.cStrings(arguments), envp = Self.cStrings(environment)
		let path = strdup(executable), cwd = directory.flatMap { strdup($0) }
		defer {
			argv.forEach { free($0) }
			envp.forEach { free($0) }
			free(path)
			free(cwd)
		}
		let argvPointers = argv + [nil], envPointers = envp + [nil]
		var reset = sigaction()
		reset.__sigaction_u.__sa_handler = SIG_DFL
		sigemptyset(&reset.sa_mask)
		var none = sigset_t()
		sigemptyset(&none)

		let descriptors = max(min(getdtablesize(), 65536), 3)

		let pid = forkpty(&fd, nil, nil, &window)
		if pid < 0 { return nil }
		if pid == 0 {
			// Pipes and sockets of the app (an answer to `ssh`, a debugged program) are none of the
			// program's business, and it would keep them open. Marked, as closing a guarded one crashes.
			for descriptor in 3..<descriptors { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
			// Signals ignored or blocked by the app would carry over to the program.
			for signal in 1..<NSIG where signal != SIGKILL && signal != SIGSTOP { _ = sigaction(signal, &reset, nil) }
			_ = sigprocmask(SIG_SETMASK, &none, nil)
			if let cwd { _ = chdir(cwd) }
			_ = execve(path, argvPointers, envPointers)
			_exit(127)
		}
		_ = fcntl(fd, F_SETFD, FD_CLOEXEC)
		_ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
		self.pid = pid
		ptyFD = fd
		self.onOutput = onOutput
		self.onExit = onExit
		reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: io)
		watcher = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: io)
		reader.setEventHandler { [self] in readAvailable() }
		reader.setCancelHandler { [fd] in close(fd) }
		watcher.setEventHandler { [self] in exited() }
		reader.resume()
		watcher.resume()
	}

	/// The program the shell runs now, nil at its prompt.
	var foregroundProgram: String? {
		let group: pid_t = lock.withLock { closed ? 0 : tcgetpgrp(ptyFD) }
		guard group > 0, group != pid else { return nil }
		var name = [CChar](repeating: 0, count: 256)
		guard proc_name(group, &name, UInt32(name.count)) > 0 else { return nil }
		return String(cString: name)
	}

	private static func cStrings(_ strings: [String]) -> [UnsafeMutablePointer<CChar>?] {
		strings.map { strdup($0) }
	}

	// MARK: Reading

	/// Reads what is there, up to `limit` bytes, and stops while the main thread is behind.
	private func readAvailable(limit: Int = 1 << 16) {
		var buffer = [UInt8](repeating: 0, count: 65536)
		var total = 0
		while total < limit {
			let n = read(ptyFD, &buffer, buffer.count)
			if n > 0 {
				deliver(Array(buffer[..<n]))
				total += n
				if lock.withLock({ paused }) { return }
			} else if n < 0, errno == EINTR {
				continue
			} else {
				return // the end, or nothing more for now
			}
		}
	}

	/// What the program left in the terminal when it ended (bounded, a child may still write).
	private func drainRemaining() {
		for _ in 0..<64 { readAvailable(limit: 1 << 16) }
	}

	private func deliver(_ bytes: [UInt8]) {
		lock.lock()
		pending += bytes
		if pending.count > Self.pauseAbove, !paused, !finished {
			paused = true
			reader.suspend()
		}
		let schedule = !scheduled
		scheduled = true
		lock.unlock()
		if schedule { DispatchQueue.main.async { [self] in drain() } }
	}

	private func drain() {
		lock.lock()
		let chunk = Array(pending.prefix(Self.batch))
		pending.removeFirst(chunk.count)
		let more = !pending.isEmpty
		scheduled = more
		if !more, paused {
			paused = false
			reader.resume()
		}
		lock.unlock()
		onOutput(chunk)
		if more { DispatchQueue.main.async { [self] in drain() } }
	}

	private func exited() {
		// Output the program left behind is read before the exit is reported.
		drainRemaining()
		var status: Int32 = 0
		while waitpid(pid, &status, 0) == -1, errno == EINTR {}
		let code: Int32? = status & 0x7F == 0 ? (status >> 8) & 0xFF : nil
		lock.lock()
		finished = true
		if paused {
			paused = false
			reader.resume()
		}
		lock.unlock()
		watcher.cancel()
		cancelReader()
		DispatchQueue.main.async { [self] in
			// The output still waiting goes first.
			lock.lock()
			let rest = pending
			pending = []
			lock.unlock()
			if !rest.isEmpty { onOutput(rest) }
			onExit(code)
		}
	}

	private func cancelReader() {
		lock.lock()
		defer { lock.unlock() }
		guard !closed else { return }
		closed = true
		reader.cancel()
	}

	// MARK: Writing and control

	/// Sends keys or pasted text to the program.
	func send(_ bytes: [UInt8]) {
		guard !bytes.isEmpty else { return }
		output.async { [self] in
			guard !lock.withLock({ closed }) else { return }
			var offset = 0
			while offset < bytes.count {
				let n = bytes[offset...].withUnsafeBytes { write(ptyFD, $0.baseAddress, $0.count) }
				if n >= 0 { offset += n; continue }
				if errno == EINTR { continue }
				guard errno == EAGAIN else { return }
				var wait = pollfd(fd: ptyFD, events: Int16(POLLOUT), revents: 0)
				_ = poll(&wait, 1, 1000)
				if lock.withLock({ closed }) { return }
			}
		}
	}

	func resize(cols: Int, rows: Int) {
		var window = winsize(ws_row: UInt16(rows), ws_col: UInt16(cols), ws_xpixel: 0, ws_ypixel: 0)
		_ = ioctl(ptyFD, TIOCSWINSZ, &window)
	}

	/// Hangs up the terminal, as closing a Terminal window does. The exit is still reported.
	func hangUp() {
		if !lock.withLock({ finished }) { kill(pid, SIGHUP) }
	}
}
