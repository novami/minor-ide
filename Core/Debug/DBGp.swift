import Foundation

/// The DBGp protocol Xdebug speaks (https://xdebug.org/docs/dbgp): packets, commands and the XML of the
/// answers. Xdebug connects to the IDE and sends `<length> NUL <xml> NUL`, the IDE answers with one
/// text line per command, `name -i <id> <flags> [-- base64 data] NUL`.
nonisolated public enum DBGp {
	/// Cuts the complete packets off the front of `buffer`. A packet that has not arrived whole stays.
	/// Nil when the bytes are not DBGp (the length is not a number, or absurd).
	public static func packets(from buffer: inout Data, limit: Int = 16 << 20) -> [Data]? {
		var found: [Data] = []
		while let nul = buffer.firstIndex(of: 0) {
			let head = buffer[buffer.startIndex..<nul]
			guard head.count <= 10, let length = Int(String(decoding: head, as: UTF8.self)), length >= 0, length <= limit else {
				return nil
			}
			let body = nul + 1
			// The XML and the NUL after it.
			guard buffer.endIndex - body >= length + 1 else { break }
			found.append(Data(buffer[body..<(body + length)]))
			buffer.removeSubrange(buffer.startIndex...(body + length))
		}
		// No length is this long. Something else is talking and could fill the memory.
		if buffer.count > 10, !buffer.prefix(11).contains(0) { return nil }
		return found
	}

	/// A command as the wire wants it. A value with a space, a quote or a backslash is quoted.
	public static func command(_ name: String, id: Int, _ arguments: [(flag: String, value: String)] = [], data: String? = nil) -> Data {
		var line = name + " -i " + String(id)
		for (flag, value) in arguments { line += " -" + flag + " " + quoted(value) }
		if let data { line += " -- " + Data(data.utf8).base64EncodedString() }
		var bytes = Data(line.utf8)
		bytes.append(0)
		return bytes
	}

	static func quoted(_ value: String) -> String {
		guard value.isEmpty || value.contains(where: { " \"\\\0\t\n".contains($0) }) else { return value }
		var text = "\""
		for character in value {
			switch character {
			case "\"", "\\": text += "\\" + String(character)
			case "\0": break
			default: text.append(character)
			}
		}
		return text + "\""
	}

	/// One XML element with its attributes, text and children.
	public final class Node: @unchecked Sendable {
		public let name: String
		public let attributes: [String: String]
		public internal(set) var text = ""
		public internal(set) var children: [Node] = []

		init(name: String, attributes: [String: String]) { (self.name, self.attributes) = (name, attributes) }

		public subscript(attribute: String) -> String? { attributes[attribute] }
		public func children(named name: String) -> [Node] { children.filter { $0.name == name } }
		public func child(named name: String) -> Node? { children.first { $0.name == name } }
	}

	/// The element tree of a packet, nil when the XML is broken.
	public static func parse(_ data: Data) -> Node? {
		let builder = Builder()
		let parser = XMLParser(data: data)
		parser.delegate = builder
		parser.shouldProcessNamespaces = false
		guard parser.parse() else { return nil }
		return builder.root
	}

	private final class Builder: NSObject, XMLParserDelegate {
		var root: Node?
		private var stack: [Node] = []

		func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
		            attributes: [String: String]) {
			let node = Node(name: name, attributes: attributes)
			if let parent = stack.last { parent.children.append(node) } else { root = node }
			stack.append(node)
		}

		func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
			_ = stack.popLast()
		}

		func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.text += string }

		func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
			stack.last?.text += String(decoding: CDATABlock, as: UTF8.self)
		}
	}

	// MARK: Answers

	/// An error element of a response.
	public struct Failure: Error, Equatable, Sendable {
		public let code: Int
		public let message: String
	}

	public static func failure(in response: Node) -> Failure? {
		guard let error = response.child(named: "error") else { return nil }
		return Failure(code: Int(error["code"] ?? "") ?? 0, message: error.child(named: "message")?.text ?? "")
	}

	/// A variable of `context_get`, `property_get` or `eval`.
	public struct Property: Sendable, Equatable {
		public var name: String
		/// What to ask for to get its children.
		public var fullName: String
		public var type: String
		public var className: String
		public var value: String
		/// The bytes of a string in the program, of which `value` may be only the start.
		public var size: Int?
		public var childCount: Int
		public var pageSize: Int
		public var children: [Property]
	}

	public static func property(_ node: Node) -> Property {
		// With `extended_properties` the names come as base64 child elements.
		func extended(_ name: String) -> String? { node.child(named: name).map { decoded($0.text, encoding: "base64") } }
		let encoding = node["encoding"]
		let text = node.children(named: "property").isEmpty ? node.text : ""
		return Property(name: extended("name") ?? node["name"] ?? "", fullName: extended("fullname") ?? node["fullname"] ?? node["name"] ?? "",
		                type: node["type"] ?? "", className: extended("classname") ?? node["classname"] ?? "",
		                value: decoded(extended("value") ?? text, encoding: encoding), size: Int(node["size"] ?? ""),
		                childCount: Int(node["numchildren"] ?? "") ?? 0, pageSize: Int(node["pagesize"] ?? "") ?? 0,
		                children: node.children(named: "property").map(property))
	}

	static func decoded(_ text: String, encoding: String?) -> String {
		guard encoding == "base64" else { return text }
		let cleaned = text.filter { !$0.isWhitespace }
		return Data(base64Encoded: cleaned).map { String(decoding: $0, as: UTF8.self) } ?? text
	}

	/// How a property reads in the variables list.
	public static func shown(_ property: Property, limit: Int = 200) -> String {
		func cut(_ text: String) -> String { text.count > limit ? String(text.prefix(limit)) + "…" : text }
		switch property.type {
		case "string": return "\"" + cut(property.value) + "\""
		case "null": return "null"
		case "bool": return property.value == "1" ? "true" : "false"
		case "array": return "array(\(property.childCount))"
		case "object": return property.className.isEmpty ? "object" : property.className
		case "resource": return "resource " + cut(property.value)
		case "uninitialized": return "uninitialized"
		default: return cut(property.value)
		}
	}

	/// The value as PHP code. Empty for an array or object, and for a string that did not come whole.
	public static func literal(_ property: Property) -> String {
		switch property.type {
		case "int", "float": return property.value
		case "bool", "null": return shown(property)
		case "string":
			// Bytes that are not UTF-8 were replaced and would be written back changed.
			guard property.value.utf8.count == property.size ?? -1, !property.value.contains("\u{FFFD}") else { return "" }
			let escaped = property.value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
			// The field has one line.
			return escaped.contains(where: \.isNewline) ? "" : "'" + escaped + "'"
		default: return ""
		}
	}

	/// A file URI of the answers as a path (percent-decoded). Nil for other schemes.
	public static func path(ofFileURI uri: String) -> String? {
		guard uri.hasPrefix("file://") else { return nil }
		var path = String(uri.dropFirst(7))
		// `file:///C:/…` has a drive, `file://host/…` a host: both are not paths of this Mac.
		if !path.hasPrefix("/") { return nil }
		path = path.removingPercentEncoding ?? path
		return path
	}

	public static func fileURI(for path: String) -> String {
		var allowed = CharacterSet.urlPathAllowed
		allowed.remove(charactersIn: "#?%")
		return "file://" + (path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path)
	}
}
