import XCTest
@testable import MinorIDE

/// Statements in strings of Go.
final class GoEmbeddedSQLTests: XCTestCase {
	private func statements(_ code: String) -> [String] {
		EmbeddedSQL.all(inGo: Array(code.utf8)).map { $0.text.replacingOccurrences(of: "\u{1}", with: "¤") }
	}

	func testFindsStatements() {
		let cases: [(String, [String])] = [
			(#"db.Query("SELECT id FROM users WHERE id = $1", id)"#, ["SELECT id FROM users WHERE id = $1"]),
			("db.Exec(`\n\tUPDATE users\n\tSET name = ?`, n)", ["\n\tUPDATE users\n\tSET name = ?"]),
			(#"q := "SELECT a " + "FROM t""#, ["SELECT a      FROM t"]),
			(#"q := "SELECT a FROM " + s.table(")") + " WHERE b = 1"; x"#, ["SELECT a FROM ¤¤¤¤¤¤¤¤¤¤¤¤¤¤¤¤¤¤¤¤ WHERE b = 1"]),
			(#"q := "SELECT \"a\" FROM t WHERE b = %d AND c = %[2]s""#, [#"SELECT  "a " FROM t WHERE b = ¤¤ AND c = ¤¤¤¤¤"#]),
			(#"q := "SELECT a FROM " + table"#, ["SELECT a FROM ¤¤¤¤¤¤¤¤¤"]),
			(#"// "SELECT a FROM t""# + "\n/* `SELECT a FROM t` */ c := '\"'; log(\"DELETE %s\", f); d := \"Select a file from the list\"", []),
			("q := \"SELECT a FROM t\nfunc f() {}", ["SELECT a FROM t"]),
			("q := `SELECT a FROM t", ["SELECT a FROM t"]),
			("q := \"", []),
		]
		for (code, expected) in cases { XCTAssertEqual(statements(code), expected, code) }
	}

	func testNumberedPlaceholders() throws {
		let source = Array("db.Query(`SELECT a FROM t WHERE b = $1 AND c = $2 OR d = $1 AND e = '$3'`)".utf8)
		let found = try XCTUnwrap(EmbeddedSQL.all(inGo: source).first)
		let blanks = found.blanks(in: source, dialect: .postgresql)
		XCTAssertEqual(blanks.map(\.name), ["$1", "$2", "$1"])
		XCTAssertEqual(found.filled(blanks, with: ["1", "x", "1"], dialect: .postgresql), "SELECT a FROM t WHERE b = '1' AND c = 'x' OR d = '1' AND e = '$3'")
	}

	/// The server publishes for the whole file, names in statements stay.
	@MainActor func testProblemsNextToThoseOfTheServer() async throws {
		let document = TextDocument(text: "package main\nvar q = \"SELECT a FROM t\"\n")
		document.language = .go
		document.sqlFileInspection = { _ in [SQLCheck.Problem(kind: .unknownTable, name: "t", range: 36..<37)] }
		document.scheduleSyntaxCheck()
		await document.syntaxCheck?.value
		document.setServerDiagnostics([EditorDiagnostic(range: 0..<7, severity: .error, message: "x", source: "compiler")])
		XCTAssertEqual(document.diagnostics.map(\.source), ["compiler", "SQL"])
		document.setServerDiagnostics([])
		XCTAssertEqual(document.diagnostics.map(\.source), ["SQL"])
		document.sqlFileInspection = { _ in [] }
		document.setServerDiagnostics([EditorDiagnostic(range: 0..<7, severity: .error, message: "x", source: "compiler")])
		document.scheduleSyntaxCheck()
		await document.syntaxCheck?.value
		XCTAssertEqual(document.diagnostics.map(\.source), ["compiler"])
	}

	func testColors() {
		func kinds(_ lines: [String]) -> [[String]] {
			var state = LexState.start
			return lines.map { line in
				var tokens: [Token] = []
				let bytes = Array(line.utf8)
				GoLexer().lex(bytes[...], state: &state, tokens: &tokens)
				return tokens.filter { $0.kind == .keyword || $0.kind == .variable }.map { String(decoding: bytes[$0.start..<$0.end], as: UTF8.self) }
			}
		}
		XCTAssertEqual(kinds(["return q(`", "  SELECT a", "  FROM t WHERE b = $1`, func() {})"]), [["return"], ["SELECT"], ["FROM", "WHERE", "$1", "func"]])
		XCTAssertEqual(kinds([#"q("SELECT a FROM t", "from here") // SELECT"#, #"q("SELECT a"#, "return"]), [["SELECT", "FROM"], ["SELECT"], ["return"]])
		XCTAssertTrue(GoLexer.isInSQL(Array(#"q("SELECT "#.utf8)[...], from: .start))
		XCTAssertFalse(GoLexer.isInSQL(Array(#"q("SELECT a FROM t", "#.utf8)[...], from: .start))
	}

	func testUsages() {
		let users = TableStructure(table: SchemaTable(name: "users"), columns: [SchemaColumn(name: "id", type: "int", notNull: true, primaryKey: true)])
		let search = PHPSchemaUsages(of: users.table, column: "id", in: [users], tables: [users.table], dialect: .postgresql)
		let source = Array(#"id := 1; db.Query("SELECT id FROM users u WHERE u.id = $1", id)"#.utf8)
		XCTAssertEqual(search.places(inGo: source).map { String(decoding: source[..<$0.lowerBound].suffix(7), as: UTF8.self) }, ["SELECT ", "HERE u."])
	}

	/// `TEST_RUNNER_MINORIDE_GO_CORPUS=<folder>` reads the Go files in it, `TEST_RUNNER_MINORIDE_GO_REPORT=<file>` gets what they hold.
	func testCorpus() throws {
		guard let folder = ProcessInfo.processInfo.environment["MINORIDE_GO_CORPUS"] else { throw XCTSkip("no folder given") }
		var files = 0, bytes = 0, found: [String] = [], slowest = (0.0, "")
		let start = Date()
		for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)) where url.pathExtension == "go" {
			guard Date().timeIntervalSince(start) < 45, let data = try? Data(contentsOf: url) else { continue }
			let begin = Date()
			for one in EmbeddedSQL.all(inGo: [UInt8](data)) { found.append(one.text.prefix(90).replacingOccurrences(of: "\n", with: "⏎").replacingOccurrences(of: "\u{1}", with: "¤")) }
			(files, bytes) = (files + 1, bytes + data.count)
			let time = Date().timeIntervalSince(begin)
			if time > slowest.0 { slowest = (time, url.lastPathComponent) }
		}
		var report = ["files \(files), \(bytes >> 20) MB, statements \(found.count), slowest \(slowest)"]
		report += found.enumerated().filter { $0.offset % max(1, found.count / 25) == 0 }.map(\.element)
		try report.joined(separator: "\n").write(toFile: XCTUnwrap(ProcessInfo.processInfo.environment["MINORIDE_GO_REPORT"]), atomically: true, encoding: .utf8)
	}
}
