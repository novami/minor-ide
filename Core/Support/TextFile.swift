import Foundation

/// What an existing file uses, so editing it does not silently change its conventions.
nonisolated public struct DetectedFormat: Equatable, Sendable {
	public var lineEnding: LineEnding?
	public var mixedLineEndings = false
	public var indentStyle: IndentStyle?
	public var indentSize: Int?
}

/// A file decoded for editing: text with "\n" line endings only (the buffer never sees "\r"),
/// plus what is needed to write it back the same way.
nonisolated public struct LoadedText: Sendable {
	public var text: String
	public var charset: Charset
	public var detected: DetectedFormat
	/// Lines as loaded, for trimming trailing whitespace only on lines the user changed.
	public var originalLines: Set<Substring>
	/// Some bytes could not be decoded: writing the text back would damage the file.
	public var isLossy = false
}

nonisolated public enum TextFile {
	/// A NUL byte in the first 8 KB marks a binary file (images, archives, compiled code).
	/// UTF-16 text has NULs too, so a UTF-16 byte order mark keeps it text.
	public static func looksBinary(_ data: Data) -> Bool {
		let head = data.prefix(8192)
		if head.starts(with: [0xFF, 0xFE]) || head.starts(with: [0xFE, 0xFF]) { return false }
		return head.contains(0)
	}

	/// Large (> 5 MB) or minified (a line over 10 000 bytes) files open without syntax
	/// colouring and analysis (plan, phase 1e).
	/// Larger files open read-only (plan: view only).
	public static let readOnlyBytes = 256 << 20

	public static func needsSimplifiedMode(_ data: Data, maxBytes: Int = 5 << 20, maxLine: Int = 10_000) -> Bool {
		if data.count > maxBytes { return true }
		return data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Bool in
			var lineStart = 0
			for (i, b) in buf.enumerated() where b == 0x0A {
				if i - lineStart > maxLine { return true }
				lineStart = i + 1
			}
			return buf.count - lineStart > maxLine
		}
	}

	/// Decodes bytes: BOMs first, then UTF-8, then the hint (e.g. windows-1250 for legacy projects).
	/// `keepLines: false` skips `originalLines` (read-only files are never saved).
	public static func load(_ data: Data, fallback: Charset = .windows1250, keepLines: Bool = true) -> LoadedText {
		var charset = Charset.utf8
		var decoded: String?
		var body = data
		if data.starts(with: [0xEF, 0xBB, 0xBF]) {
			charset = .utf8bom
			body = data.dropFirst(3)
			decoded = String(data: body, encoding: .utf8)
		} else if data.starts(with: [0xFE, 0xFF]) {
			charset = .utf16be
			decoded = String(data: data.dropFirst(2), encoding: .utf16BigEndian)
		} else if data.starts(with: [0xFF, 0xFE]) {
			charset = .utf16le
			decoded = String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
		} else if let utf8 = String(data: data, encoding: .utf8) {
			decoded = utf8
		} else {
			charset = fallback
			decoded = String(data: data, encoding: fallback.encoding)
		}
		var text = decoded ?? String(decoding: body, as: UTF8.self)
		let normalized = normalizeLineEndings(text)
		var detected = detect(normalized.text)
		detected.lineEnding = normalized.dominant
		detected.mixedLineEndings = normalized.mixed
		text = normalized.text
		let lines = keepLines ? linesWithTrailingWhitespace(text) : []
		return LoadedText(text: text, charset: charset, detected: detected, originalLines: lines, isLossy: decoded == nil)
	}

	/// The lines that end in a space or a tab: only they are changed by trimming, so only they
	/// need remembering to keep them as they were.
	public static func linesWithTrailingWhitespace(_ text: String) -> Set<Substring> {
		var text = text
		var found = Set<Substring>()
		text.withUTF8 { bytes in
			var start = 0
			for i in 0...bytes.count where i == bytes.count || bytes[i] == 0x0A {
				if i > start, bytes[i - 1] == 0x20 || bytes[i - 1] == 0x09 {
					found.insert(Substring(String(decoding: bytes[start..<i], as: UTF8.self)))
				}
				start = i + 1
			}
		}
		return found
	}

	/// The first character of `text` that `charset` cannot store (saving would write "?"),
	/// or nil when it can store all of them.
	public static func firstUnencodable(_ text: String, charset: Charset) -> Character? {
		let encoding = charset.encoding
		guard !text.canBeConverted(to: encoding) else { return nil }
		return text.first { !String($0).canBeConverted(to: encoding) }
	}

	/// Encodes buffer text ("\n" only) for writing with the given settings.
	public static func save(_ text: String, settings: FormatSettings, originalLines: Set<Substring> = []) -> Data {
		var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
		switch settings.trimTrailingWhitespace {
		case .none: break
		case .all: lines = lines.map { endsInBlank($0) ? trimmingTrailing($0) : $0 }
		case .modifiedLines:
			lines = lines.map { endsInBlank($0) && !originalLines.contains(Substring($0)) ? trimmingTrailing($0) : $0 }
		}
		var out = lines.joined(separator: "\n")
		if settings.insertFinalNewline, !out.isEmpty, !out.hasSuffix("\n") { out += "\n" }
		if settings.lineEnding != .lf { out = out.replacingOccurrences(of: "\n", with: settings.lineEnding.string) }
		var data = Data()
		if settings.charset == .utf8bom { data.append(contentsOf: [0xEF, 0xBB, 0xBF]) }
		if settings.charset == .utf16be { data.append(contentsOf: [0xFE, 0xFF]) }
		if settings.charset == .utf16le { data.append(contentsOf: [0xFF, 0xFE]) }
		// Characters the charset cannot store become "?". The app asks first (firstUnencodable).
		data.append(out.data(using: settings.charset.encoding, allowLossyConversion: true) ?? Data(out.utf8))
		return data
	}

	/// Writes atomically without changing what the file is: a symbolic link keeps pointing at its
	/// target (the target is written) and the file keeps its permissions (executable scripts stay executable),
	/// owner and group (when the user may set them), ACL and extended attributes (tags, Finder info).
	public static func write(_ data: Data, to url: URL) throws {
		let target = url.resolvingSymlinksInPath()
		let fm = FileManager.default
		guard fm.fileExists(atPath: target.path) else {
			try data.write(to: target, options: .atomic)
			return
		}
		let temp = target.deletingLastPathComponent()
			.appendingPathComponent(".\(target.lastPathComponent).\(UUID().uuidString.prefix(8)).tmp")
		// Private until it has the old file's permissions.
		guard fm.createFile(atPath: temp.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
			throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temp.path])
		}
		do {
			// Flushed before the rename, else a crash or power loss could leave the new name with no content.
			let handle = try FileHandle(forWritingTo: temp)
			defer { try? handle.close() }
			try handle.write(contentsOf: data)
			try handle.synchronize()
			// Permissions, owner, ACL and extended attributes of the old file. A different owner
			// cannot be set without privileges, then everything else is copied and the user owns the file.
			if copyfile(target.path, temp.path, nil, copyfile_flags_t(COPYFILE_METADATA)) != 0 {
				guard copyfile(target.path, temp.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) == 0 else {
					throw CocoaError(.fileWriteUnknown)
				}
				if let permissions = (try? fm.attributesOfItem(atPath: target.path))?[.posixPermissions] {
					try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: temp.path)
				}
			}
			utimes(temp.path, nil) // copyfile also copied the old modification time

			guard rename(temp.path, target.path) == 0 else {
				throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
			}
		} catch {
			try? fm.removeItem(at: temp)
			throw error
		}
	}

	private static func endsInBlank(_ line: String) -> Bool {
		line.utf8.last == 0x20 || line.utf8.last == 0x09
	}

	static func trimmingTrailing(_ line: String) -> String {
		var s = Substring(line)
		while let last = s.last, last == " " || last == "\t" { s.removeLast() }
		return String(s)
	}

	/// Converts all line endings to "\n" and reports the most common original one.
	static func normalizeLineEndings(_ text: String) -> (text: String, dominant: LineEnding?, mixed: Bool) {
		var lf = 0, crlf = 0, cr = 0
		var source = text
		// Counted in place. The text is copied only when it has "\r" to remove.
		let out: [UInt8]? = source.withUTF8 { bytes in
			for (i, b) in bytes.enumerated() {
				if b == 0x0A {
					if i > 0, bytes[i - 1] == 0x0D { crlf += 1 } else { lf += 1 }
				} else if b == 0x0D, i + 1 == bytes.count || bytes[i + 1] != 0x0A {
					cr += 1
				}
			}
			guard crlf + cr > 0 else { return nil }
			var out = [UInt8]()
			out.reserveCapacity(bytes.count)
			for (i, b) in bytes.enumerated() {
				if b == 0x0D {
					if i + 1 < bytes.count, bytes[i + 1] == 0x0A { continue }
					out.append(0x0A)
				} else {
					out.append(b)
				}
			}
			return out
		}
		let counts: [(LineEnding, Int)] = [(.lf, lf), (.crlf, crlf), (.cr, cr)]
		let used = counts.filter { $0.1 > 0 }
		let dominant = used.max { $0.1 < $1.1 }?.0
		let normalized = out.map { String(decoding: $0, as: UTF8.self) } ?? text
		return (normalized, dominant, used.count > 1)
	}

	/// Guesses indentation from leading whitespace: tabs vs spaces, and the most common
	/// step between consecutive indented lines for spaces.
	public static func detect(_ text: String) -> DetectedFormat {
		var tabLines = 0, spaceLines = 0
		var steps: [Int: Int] = [:]
		var previous = 0
		// Only the first 20 000 lines. Split is eager, so cut the text before splitting.
		var end = text.utf8.endIndex, newlines = 0
		for i in text.utf8.indices where text.utf8[i] == 0x0A {
			newlines += 1
			if newlines == 20_000 { end = i; break }
		}
		for line in text[..<end].split(separator: "\n", omittingEmptySubsequences: true) {
			guard let first = line.first, first == " " || first == "\t" else {
				if !line.allSatisfy(\.isWhitespace) { previous = 0 }
				continue
			}
			if line.allSatisfy(\.isWhitespace) { continue }
			if first == "\t" {
				tabLines += 1
				continue
			}
			let width = line.prefix { $0 == " " }.count
			// " * " continuation lines of doc comments do not indicate indentation
			if line.dropFirst(width).hasPrefix("*") { continue }
			spaceLines += 1
			let step = abs(width - previous)
			if step >= 2 && step <= 8 { steps[step, default: 0] += 1 }
			previous = width
		}
		var d = DetectedFormat()
		if tabLines > spaceLines {
			d.indentStyle = .tab
		} else if let size = steps.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) })?.key {
			// One space in front of a line is alignment, not indentation.
			d.indentStyle = .space
			d.indentSize = size
		}
		return d
	}
}
