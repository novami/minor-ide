import Foundation

/// Splits a stream of `Content-Length` framed messages (JSON-RPC, DAP). A header or message
/// over the limit marks the stream as broken.
nonisolated public struct MessageFrames {
	static let maxMessage = 256 << 20
	private static let maxHeader = 64 << 10

	private var buffer = Data()
	private(set) var broken = false

	public init() {}

	/// The bodies of the messages completed by `data`.
	mutating func append(_ data: Data) -> [Data] {
		guard !broken else { return [] }
		buffer.append(data)
		var messages: [Data] = []
		while !broken, let body = next() { messages.append(body) }
		if broken { buffer = Data() }
		return messages
	}

	static func frame(_ body: Data) -> Data {
		var frame = Data("Content-Length: \(body.count)\r\n\r\n".utf8)
		frame.append(body)
		return frame
	}

	/// Extracts one complete frame from the buffer, skipping malformed headers.
	private mutating func next() -> Data? {
		while let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) {
			let header = String(decoding: buffer[buffer.startIndex..<headerEnd.lowerBound], as: UTF8.self)
			guard let length = Self.contentLength(header) else {
				buffer.removeSubrange(buffer.startIndex..<headerEnd.upperBound)
				continue
			}
			guard length <= Self.maxMessage else {
				broken = true
				return nil
			}
			guard buffer.distance(from: headerEnd.upperBound, to: buffer.endIndex) >= length else { return nil }
			let bodyEnd = buffer.index(headerEnd.upperBound, offsetBy: length)
			let body = Data(buffer[headerEnd.upperBound..<bodyEnd])
			buffer.removeSubrange(buffer.startIndex..<bodyEnd)
			return body
		}
		if buffer.count > Self.maxHeader { broken = true }
		return nil
	}

	private static func contentLength(_ header: String) -> Int? {
		for line in header.split(separator: "\r\n") {
			let parts = line.split(separator: ":", maxSplits: 1)
			guard parts.count == 2, parts[0].lowercased() == "content-length" else { continue }
			return Int(parts[1].trimmingCharacters(in: .whitespaces)).flatMap { $0 >= 0 ? $0 : nil }
		}
		return nil
	}
}
