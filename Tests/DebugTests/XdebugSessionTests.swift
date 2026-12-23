import XCTest
@testable import MinorIDE

final class DBGpTests: XCTestCase {
	func testPacketsAreCutWhereTheyEndAndPartialOnesWait() {
		var buffer = Data("4\0<a/>\0".utf8)
		buffer.append(Data("5\0<b".utf8))
		XCTAssertEqual(DBGp.packets(from: &buffer)?.map { String(decoding: $0, as: UTF8.self) }, ["<a/>"])
		buffer.append(Data("c/>\0".utf8))
		XCTAssertEqual(DBGp.packets(from: &buffer)?.map { String(decoding: $0, as: UTF8.self) }, ["<bc/>"])
		XCTAssertTrue(buffer.isEmpty)
		var junk = Data("GET / HTTP/1.1\0".utf8)
		XCTAssertNil(DBGp.packets(from: &junk))
		var endless = Data("GET / HTTP/1.1".utf8)
		XCTAssertNil(DBGp.packets(from: &endless))
	}

	func testCommandsQuoteWhatNeedsIt() {
		let bytes = DBGp.command("property_get", id: 7, [(flag: "n", value: "$a['b c']"), (flag: "d", value: "1")], data: nil)
		XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "property_get -i 7 -n \"$a['b c']\" -d 1\0")
		let eval = DBGp.command("eval", id: 2, data: "1+1")
		XCTAssertEqual(String(decoding: eval, as: UTF8.self), "eval -i 2 -- MSsx\0")
		XCTAssertEqual(DBGp.quoted(#"a"b\c"#), #""a\"b\\c""#)
	}

	func testPropertiesDecodeAndShow() throws {
		let xml = """
		<response><property name="$s" fullname="$s" type="string" size="5" encoding="base64"><![CDATA[aGVsbG8=]]></property>\
		<property name="$a" fullname="$a" type="array" children="1" numchildren="2" pagesize="100">\
		<property name="0" fullname="$a[0]" type="int"><![CDATA[1]]></property></property>\
		<property name="$o" fullname="$o" type="object" classname="App\\User" children="1" numchildren="3"/>\
		<property name="$n" fullname="$n" type="null"/></response>
		"""
		let node = try XCTUnwrap(DBGp.parse(Data(xml.utf8)))
		let properties = node.children(named: "property").map(DBGp.property)
		XCTAssertEqual(properties.map { DBGp.shown($0) }, ["\"hello\"", "array(2)", "App\\User", "null"])
		XCTAssertEqual(properties[1].children.first?.fullName, "$a[0]")
		XCTAssertEqual(properties[1].children.count, 1)
		XCTAssertEqual(properties[1].childCount, 2)
	}

	func testValuesAsCodeToEdit() throws {
		func literal(_ type: String, _ value: String, size: Int? = nil) throws -> String {
			let size = size.map { " size=\"\($0)\"" } ?? ""
			let xml = "<property name=\"$x\" type=\"\(type)\"\(size) encoding=\"base64\">\(Data(value.utf8).base64EncodedString())</property>"
			return DBGp.literal(DBGp.property(try XCTUnwrap(DBGp.parse(Data(xml.utf8)))))
		}
		XCTAssertEqual(try literal("int", "5"), "5")
		XCTAssertEqual(try literal("bool", "1"), "true")
		XCTAssertEqual(try literal("null", ""), "null")
		XCTAssertEqual(try literal("string", #"a'b\c"#, size: 5), #"'a\'b\\c'"#)
		// Only the start came, or it does not fit the field: writing it back would lose the rest.
		XCTAssertEqual(try literal("string", "abc", size: 5000), "")
		XCTAssertEqual(try literal("string", "a\nb", size: 3), "")
		XCTAssertEqual(try literal("array", ""), "")
	}

	func testErrorsAndFileURIs() throws {
		let node = try XCTUnwrap(DBGp.parse(Data(#"<response><error code="206"><message><![CDATA[bad]]></message></error></response>"#.utf8)))
		XCTAssertEqual(DBGp.failure(in: node), DBGp.Failure(code: 206, message: "bad"))
		XCTAssertEqual(DBGp.path(ofFileURI: "file:///a%20b/c.php"), "/a b/c.php")
		XCTAssertNil(DBGp.path(ofFileURI: "dbgp://x"))
		XCTAssertEqual(DBGp.fileURI(for: "/a b/c.php"), "file:///a%20b/c.php")
	}

	func testPathMappingPrefersTheLongestFolder() {
		let maps = [PathMapping(local: "/Users/me/app", remote: "/var/www"), PathMapping(local: "/Users/me/app/vendor", remote: "/opt/vendor")]
		XCTAssertEqual(PathMapping.remote("/Users/me/app/src/A.php", maps), "/var/www/src/A.php")
		XCTAssertEqual(PathMapping.remote("/Users/me/app/vendor/x.php", maps), "/opt/vendor/x.php")
		XCTAssertEqual(PathMapping.local("/var/www/src/A.php", maps), "/Users/me/app/src/A.php")
		XCTAssertEqual(PathMapping.local("/other/x.php", maps), "/other/x.php")
		XCTAssertEqual(PathMapping.remote("/Users/me/application/x.php", maps), "/Users/me/application/x.php")
	}
}

/// Xdebug as a script plays it: connects, introduces itself and answers the commands it is sent.
private final class FakeXdebug: @unchecked Sendable {
	private let descriptor: Int32
	private(set) var commands: [String] = []
	private let lock = NSLock()
	var answer: ((_ name: String, _ id: String, _ line: String) -> String?)?

	init?(port: Int) {
		descriptor = socket(AF_INET, SOCK_STREAM, 0)
		var address = sockaddr_in()
		address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
		address.sin_family = sa_family_t(AF_INET)
		address.sin_port = UInt16(port).bigEndian
		address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
		let status = withUnsafePointer(to: &address) {
			$0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
		}
		guard status == 0 else { return nil }
	}

	func send(_ xml: String) {
		let bytes = Array("\(xml.utf8.count)\0\(xml)\0".utf8)
		_ = write(descriptor, bytes, bytes.count)
	}

	var received: [String] { lock.withLock { commands } }

	func run() {
		Thread.detachNewThread { [self] in
			var pending = Data()
			var chunk = [UInt8](repeating: 0, count: 4096)
			while true {
				let count = read(descriptor, &chunk, chunk.count)
				if count <= 0 { return }
				pending.append(chunk, count: count)
				while let nul = pending.firstIndex(of: 0) {
					let line = String(decoding: pending[pending.startIndex..<nul], as: UTF8.self)
					pending.removeSubrange(pending.startIndex...nul)
					lock.withLock { commands.append(line) }
					let words = line.split(separator: " ").map(String.init)
					let id = zip(words, words.dropFirst()).first { $0.0 == "-i" }?.1 ?? "0"
					if let reply = answer?(words[0], id, line) { send(reply) }
				}
			}
		}
	}

	func hangUp() { shutdown(descriptor, SHUT_RDWR); close(descriptor) }
}

final class XdebugSessionTests: XCTestCase {
	private final class Events: @unchecked Sendable {
		private let lock = NSLock()
		private var list: [DebugEvent] = []
		func add(_ event: DebugEvent) { lock.withLock { list.append(event) } }
		var all: [DebugEvent] { lock.withLock { list } }
		func wait(for event: DebugEvent) async -> Bool {
			for _ in 0..<300 {
				if all.contains(event) { return true }
				try? await Task.sleep(for: .milliseconds(10))
			}
			return false
		}
	}

	private static let ns = #"xmlns="urn:debugger_protocol_v1" xmlns:xdebug="https://xdebug.org/dbgp/xdebug""#

	func testListeningSessionStopsReadsVariablesAndWaitsForTheNextScript() async throws {
		let events = Events()
		let file = URL(fileURLWithPath: "/Users/me/app/a.php")
		let session = XdebugSession(port: 0, mappings: [PathMapping(local: "/Users/me/app", remote: "/var/www")]) { events.add($0) }
		try await session.start(breakpoints: [file: [Breakpoint(line: 5, condition: "$i > 1")]])
		let port = session.listeningPort
		XCTAssertGreaterThan(port, 0)
		let ns = Self.ns
		let peer = try XCTUnwrap(FakeXdebug(port: port))
		peer.answer = { name, id, line in
			let head = "<response \(ns) command=\"\(name)\" transaction_id=\"\(id)\""
			switch name {
			case "feature_set": return head + " success=\"1\"/>"
			case "breakpoint_set": return head + " id=\"42\" state=\"enabled\"/>"
			case "run":
				return head + " status=\"break\" reason=\"ok\"><xdebug:message filename=\"file:///var/www/a.php\" lineno=\"5\"/></response>"
			case "stack_get":
				return head + "><stack level=\"0\" type=\"file\" filename=\"file:///var/www/a.php\" lineno=\"5\" where=\"{main}\"/>"
					+ "<stack level=\"1\" type=\"file\" filename=\"file:///var/www/b.php\" lineno=\"9\" where=\"App\\run\"/></response>"
			case "context_get":
				return head + "><property name=\"$i\" fullname=\"$i\" type=\"int\"><![CDATA[2]]></property>"
					+ "<property name=\"$list\" fullname=\"$list\" type=\"array\" children=\"1\" numchildren=\"2\"/></response>"
			case "property_get":
				return head + "><property name=\"$list\" fullname=\"$list\" type=\"array\" children=\"1\" numchildren=\"2\">"
					+ "<property name=\"0\" fullname=\"$list[0]\" type=\"string\" encoding=\"base64\"><![CDATA[YQ==]]></property>"
					+ "<property name=\"1\" fullname=\"$list[1]\" type=\"int\"><![CDATA[7]]></property></property></response>"
			case "eval":
				return head + "><property type=\"int\"><![CDATA[3]]></property></response>"
			case "step_over": return head + " status=\"stopping\" reason=\"ok\"/>"
			case "stop": return head + " status=\"stopped\" reason=\"ok\"/>"
			default: return nil
			}
		}
		peer.run()
		peer.send("<init \(ns) appid=\"1\" idekey=\"x\" language=\"PHP\" protocol_version=\"1.0\" fileuri=\"file:///var/www/a.php\"/>")

		let stopped = DebugEvent.stopped(thread: 1, reason: "ok", message: nil)
		let reached = await events.wait(for: stopped)
		XCTAssertTrue(reached, "\(events.all)")
		// The breakpoint went out with the path as the program sees it, and its condition as base64.
		let breakpoint = try XCTUnwrap(peer.received.first { $0.hasPrefix("breakpoint_set") })
		XCTAssertTrue(breakpoint.contains("-f file:///var/www/a.php -n 5 -- " + Data("$i > 1".utf8).base64EncodedString()), breakpoint)

		let frames = try await session.stack(thread: 1)
		XCTAssertEqual(frames.map(\.function), ["{main}", "App\\run"])
		XCTAssertEqual(frames.first?.file?.path, "/Users/me/app/a.php")
		XCTAssertEqual(frames.last?.file?.path, "/Users/me/app/b.php")
		let variables = try await session.variables(frame: 0)
		XCTAssertEqual(variables.map(\.name), ["$i", "$list", "Superglobals", "Constants"])
		XCTAssertEqual(variables.first?.value, "2")
		let children = try await session.variables(reference: try XCTUnwrap(variables.dropFirst().first).reference)
		XCTAssertEqual(children.map(\.value), ["\"a\"", "7"])
		let evaluated = try await session.evaluate("1+2", frame: 0)
		XCTAssertEqual(evaluated.value, "3")

		try await session.step(.over, thread: 1)
		// Waiting once at the start, and again after the script ended.
		for _ in 0..<300 where events.all.filter({ $0 == .waiting(port: port) }).count < 2 { try await Task.sleep(for: .milliseconds(10)) }
		XCTAssertEqual(events.all.filter { $0 == .waiting(port: port) }.count, 2, "\(events.all)")
		XCTAssertTrue(peer.received.contains { $0.hasPrefix("stop") })
		session.stop()
		peer.hangUp()
	}

	func testStopsOnExceptionsAndChangesAValue() async throws {
		let events = Events(), ns = Self.ns
		let session = XdebugSession(port: 0, mappings: [], stopsOnExceptions: true) { events.add($0) }
		try await session.start(breakpoints: [:])
		let peer = try XCTUnwrap(FakeXdebug(port: session.listeningPort))
		peer.answer = { name, id, line in
			let head = "<response \(ns) command=\"\(name)\" transaction_id=\"\(id)\""
			switch name {
			case "breakpoint_set": return head + " id=\"\(line.contains("Error") ? 8 : 7)\"/>"
			case "run":
				return head + " status=\"break\" reason=\"ok\"><xdebug:message filename=\"file:///a.php\" lineno=\"5\" exception=\"LogicException\">"
					+ "<![CDATA[no]]></xdebug:message></response>"
			case "context_get":
				return line.contains("-c 0") ? head + "><property name=\"$i\" fullname=\"$i\" type=\"int\"><![CDATA[2]]></property>"
					+ "<property name=\"$this\" fullname=\"$this\" type=\"object\"/></response>"
					: head + "><property name=\"E_ALL\" fullname=\"E_ALL\" type=\"int\"><![CDATA[1]]></property></response>"
			case "property_set": return head + " success=\"\(line.hasSuffix(Data("7".utf8).base64EncodedString()) ? 1 : 0)\"/>"
			default: return head + " success=\"1\"/>"
			}
		}
		peer.run()
		peer.send("<init \(ns) fileuri=\"file:///a.php\"/>")
		let reached = await events.wait(for: .stopped(thread: 1, reason: "exception", message: "LogicException: no"))
		XCTAssertTrue(reached, "\(events.all)")
		XCTAssertEqual(peer.received.filter { $0.hasPrefix("breakpoint_set") }.map { $0.components(separatedBy: " -x ").last }, ["Exception", "Error"])

		let variables = try await session.variables(frame: 1)
		XCTAssertNil(variables[1].target)
		let constants = try await session.variables(reference: try XCTUnwrap(variables.last).reference)
		XCTAssertNil(constants.first?.target)
		let target = try XCTUnwrap(variables.first?.target)
		XCTAssertEqual(target.literal, "2")
		try await session.setValue("7", of: target)
		XCTAssertTrue(peer.received.contains { $0.hasPrefix("property_set") && $0.contains("-n $i -d 1 -c 0 -- ") }, "\(peer.received)")
		do {
			try await session.setValue("7 +", of: target)
			XCTFail("a refused value was taken")
		} catch let failure as XdebugSession.Failure { XCTAssertEqual(failure.message, Strings.debug.valueRefused) }

		try await session.setStopsOnExceptions(false)
		XCTAssertEqual(peer.received.filter { $0.hasPrefix("breakpoint_remove") }.map { $0.suffix(1) }, ["7", "8"])
		session.stop()
		peer.hangUp()
	}

	func testSecondConnectionIsRefusedWhileOneRuns() async throws {
		let session = XdebugSession(port: 0, mappings: []) { _ in }
		try await session.start(breakpoints: [:])
		let first = try XCTUnwrap(FakeXdebug(port: session.listeningPort))
		first.send("<init xmlns=\"urn:debugger_protocol_v1\" fileuri=\"file:///a.php\"/>")
		try await Task.sleep(for: .milliseconds(200))
		let second = try XCTUnwrap(FakeXdebug(port: session.listeningPort))
		var byte: UInt8 = 0
		// The refused one is closed by the session: reading ends at once.
		var chunk = [UInt8](repeating: 0, count: 1)
		let count = read(second.descriptorForTest, &chunk, 1)
		XCTAssertEqual(count, 0)
		_ = byte
		byte = 0
		session.stop()
		first.hangUp()
	}

	func testPortInUseIsReported() async throws {
		let first = XdebugSession(port: 0, mappings: []) { _ in }
		try await first.start(breakpoints: [:])
		let second = XdebugSession(port: UInt16(first.listeningPort), mappings: []) { _ in }
		do {
			try await second.start(breakpoints: [:])
			XCTFail("the port was free")
		} catch let failure as XdebugSession.Failure {
			XCTAssertTrue(failure.message.contains(String(first.listeningPort)))
		}
		first.stop()
	}
}

private extension FakeXdebug {
	var descriptorForTest: Int32 { Mirror(reflecting: self).children.first { $0.label == "descriptor" }?.value as? Int32 ?? -1 }
}
