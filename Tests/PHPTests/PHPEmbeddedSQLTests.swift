import XCTest
@testable import MinorIDE

/// SQL in strings of PHP.
final class PHPEmbeddedSQLTests: XCTestCase {
	private func found(_ code: String) -> [String] {
		PHPEmbeddedSQL.all(in: PHPParser.parse(Array(("<?php " + code).utf8))).map { $0.text.replacingOccurrences(of: "\u{1}", with: "¤") }
	}

	func testStatements() {
		XCTAssertEqual(found("$db->query('SELECT * FROM a WHERE b = ?', $x);"), ["SELECT * FROM a WHERE b = ?"])
		XCTAssertEqual(found(#"q("SELECT * FROM {$t} WHERE a = $id");"#), ["SELECT * FROM ¤¤¤¤ WHERE a = ¤¤¤"])
		XCTAssertEqual(found("q('SELECT a ' . 'FROM b' . $x . ' LIMIT 1');"), ["SELECT a      FROM b¤¤¤¤¤¤¤¤¤¤ LIMIT 1"])
		XCTAssertEqual(found("q('SELECT a FROM b ORDER BY ' . $x);"), ["SELECT a FROM b ORDER BY ¤¤¤¤¤¤"])
		XCTAssertEqual(found("$s = <<<SQL\n\tselect 1\n\tSQL;"), ["\tselect 1"])
		XCTAssertEqual(found("q('\n\tDELETE FROM a');"), ["\n\tDELETE FROM a"])
		XCTAssertEqual(found("sprintf('UPDATE a SET b = %d WHERE c LIKE \\'x%\\'', 1);"), ["UPDATE a SET b = ¤¤ WHERE c LIKE  'x% '"])
		XCTAssertEqual(found("q('select id from users');"), ["select id from users"])
	}

	func testOtherTexts() {
		XCTAssertEqual(found("a('DELETE'); a('Select a file from the list'); a('update your profile'); a('SELECTED x'); a('with care');"), [])
		XCTAssertEqual(found("a('CREATE an account'); a('delete me'); a('UPDATE available'); a(\"$x SELECT\"); a('');"), [])
	}

	func testFillingIn() {
		let source = Array("<?php q('SELECT * FROM a WHERE b = ? AND c = :name AND d = \\'?\\' ORDER BY ' . $order);".utf8)
		guard let sql = PHPEmbeddedSQL.at(20, in: PHPParser.parse(source)) else { return XCTFail("nothing found") }
		let blanks = sql.blanks(in: source, dialect: .mysql)
		XCTAssertEqual(blanks.map(\.name), ["?", ":name", "$order"])
		XCTAssertEqual(sql.filled(blanks, with: ["1", "O'Neil", "id"], dialect: .mysql), "SELECT * FROM a WHERE b = 1 AND c = 'O''Neil' AND d = '?' ORDER BY id")
		let open = Array(#"<?php q("SELECT * FROM {$t} WHERE a = $id");"#.utf8)
		guard let part = PHPEmbeddedSQL.at(12, in: PHPParser.parse(open)) else { return XCTFail("nothing found") }
		XCTAssertEqual(part.blanks(in: open, dialect: .mysql).map(\.name), ["$t", "$id"])
		XCTAssertEqual(part.filled(part.blanks(in: open, dialect: .mysql), with: ["b", "2"], dialect: .mysql), "SELECT * FROM b WHERE a = 2")
	}

	/// The statement that runs is the one PHP would send.
	func testFilledIsWhatPHPSends() {
		func filled(_ code: String, _ values: [String] = [], _ dialect: SQLStatements.Dialect = .mysql) -> String? {
			let source = Array(("<?php q(" + code + ");").utf8)
			return PHPEmbeddedSQL.all(in: PHPParser.parse(source)).first.map { $0.filled($0.blanks(in: source, dialect: dialect), with: values, dialect: dialect) }
		}
		XCTAssertEqual(filled(#"'SELECT \'x\' FROM a WHERE b REGEXP \'\d\\\\\''"#), #"SELECT 'x' FROM a WHERE b REGEXP '\d\\'"#)
		XCTAssertEqual(filled(#""SELECT \"a\" FROM b -- it's ?\nWHERE c = ?""#, ["1"]), "SELECT \"a\" FROM b -- it's ?\nWHERE c = 1")
		XCTAssertEqual(filled("<<<'SQL'\nSELECT 'a\\n' FROM b\nSQL"), "SELECT 'a\\n' FROM b")
		XCTAssertEqual(filled(#""SELECT 'it\\'s ?' FROM a /* ? */ WHERE b = ?""#, [#"x\"#]), #"SELECT 'it\'s ?' FROM a /* ? */ WHERE b = 'x\\'"#)
		XCTAssertEqual(filled("'SELECT a::text FROM b WHERE c = :c'", [#"x\"#], .postgresql), #"SELECT a::text FROM b WHERE c = 'x\'"#)
	}

	func testListOfValues() {
		func filled(_ value: String) -> String? {
			let source = Array("<?php q('SELECT a FROM b WHERE c IN (?)');".utf8)
			return PHPEmbeddedSQL.all(in: PHPParser.parse(source)).first.map { $0.filled($0.blanks(in: source, dialect: .mysql), with: [value], dialect: .mysql) }
		}
		for (value, list) in [("1, 2", "1, 2"), ("(1,2)", "1, 2"), ("x, 'a, b', O", "'x', 'a, b', 'O'"), ("5", "5")] {
			XCTAssertEqual(filled(value), "SELECT a FROM b WHERE c IN (\(list))", value)
		}
	}

	func testPartsAndNumbers() {
		func filled(_ code: String, _ values: [String], _ dialect: SQLStatements.Dialect) -> String? {
			let source = Array("<?php q('\(code)');".utf8)
			return PHPEmbeddedSQL.all(in: PHPParser.parse(source)).first.map { $0.filled($0.blanks(in: source, dialect: dialect), with: values, dialect: dialect) }
		}
		XCTAssertEqual(filled("SELECT * FROM ?name WHERE a = ? ORDER BY ?order", ["b", "007", "c DESC"], .mysql), "SELECT * FROM b WHERE a = '007' ORDER BY c DESC")
		XCTAssertEqual(filled("SELECT a FROM b WHERE c = ? # it is ?\n AND d = ?", ["-1.5", "1e5"], .mysql), "SELECT a FROM b WHERE c = -1.5 # it is ?\n AND d = '1e5'")
		XCTAssertEqual(filled("SELECT a FROM b WHERE c ?? :key AND d = ?", ["k", "5"], .postgresql), "SELECT a FROM b WHERE c ? 'k' AND d = '5'")
	}

	/// Where the list may open while a string is typed, and where PHP templates have no place.
	@MainActor func testPlacesOfNames() {
		func isNamed(_ code: String) -> Bool {
			let editor = EditorView(text: "<?php\n" + code)
			editor.language = .php
			return editor.isInNamedString(editor.rope.byteCount)
		}
		for code in ["q('SELECT ", "q('SELECT a, ", "q(\"UPDATE a SET ", "$a['", "$a['ke", "t('us", "q('SELECT 1 '\n . ' WHERE "] { XCTAssertTrue(isNamed(code), code) }
		for code in ["", "$a", "q('SELECT 1'); $a", "$a = 'te", "f(1, 'te", "$a = 'Select a "] { XCTAssertFalse(isNamed(code), code) }
	}

	// MARK: Tables of Nette Database

	private let library = """
	<?php
	namespace Nette\\Database { class Explorer { public function table(string $table): Table\\Selection {} } }
	namespace Nette\\Database\\Table {
		class ActiveRow { public function ref(string $key): ?self {} public function related(string $key): GroupedSelection {} }
		/** @template T of ActiveRow
		 * @implements \\Iterator<T> */
		class Selection implements \\Iterator {
			/** @return static<T> */ public function where($c): static {}
			/** @return ?T */ public function fetch(): ?ActiveRow {}
			/** @return T[] */ public function fetchAll(): array {}
			public function insert(iterable $data): ActiveRow|int {}
		}
		class GroupedSelection extends Selection {}
	}
	namespace {
		class Users {
			public function __construct(private Nette\\Database\\Explorer $db) {}
			public function find(int $id): ?Nette\\Database\\Table\\ActiveRow { $row = $this->db->table('users')->where('id')->fetch(); return $row ?: null; }
			public function pair(): Nette\\Database\\Table\\ActiveRow { $this->db->table('a'); return $this->db->table('b')->fetch(); }
		}
	}
	"""

	private func index() -> PHPIndex {
		let index = PHPIndex()
		index.update("lib.php", source: Array(library.utf8))
		return index
	}

	private func marked(_ code: String) -> (offset: Int, source: [UInt8]) {
		var bytes = Array(("<?php function f(Nette\\Database\\Explorer $db, Users $users) { " + code).utf8)
		let offset = bytes.firstIndex(of: UInt8(ascii: "^")) ?? 0
		bytes.remove(at: offset)
		return (offset, bytes)
	}

	func testRowsKnowTheirTable() {
		func tables(_ code: String) -> [String] {
			let (offset, source) = marked(code)
			return PHPCompletion.proposals(at: offset, source: source, path: "main.php", index: index()).tables
		}
		XCTAssertEqual(tables("$db->table('users')->where('id')->fetch()->^ }"), ["users"])
		XCTAssertEqual(tables("foreach ($db->table('users')->where('id') as $u) { $u->^ } }"), ["users"])
		XCTAssertEqual(tables("$db->table('users')->fetchAll()[1]->^ }"), ["users"])
		XCTAssertEqual(tables("$db->table('users')->fetch()->ref('cities')->^ }"), ["cities"])
		XCTAssertEqual(tables("foreach ($db->table('users')->fetch()->related('orders.user_id') as $o) { $o->^ } }"), ["orders"])
		// From what the body of the method returns.
		XCTAssertEqual(tables("$users->find(1)->^ }"), ["users"])
		XCTAssertEqual(tables("$users->pair()->^ }"), ["b"])
	}

	func testPlacesForNames() {
		func context(_ code: String) -> PHPStringContext? {
			let (offset, source) = marked(code)
			return PHPStringContext.find(at: offset, source: source, path: "main.php", index: index())
		}
		XCTAssertEqual(context("$db->table('us^'); }")?.wantsTable, true)
		XCTAssertEqual(context("$db->table('^\n $x = 1; }")?.wantsTable, true)
		XCTAssertEqual(context("$db->table('users')->where('na^ = ?', 1); }")?.tables, ["users"])
		XCTAssertEqual(context("$db->table('users')->insert(['na^' => 1]); }")?.tables, ["users"])
		XCTAssertEqual(context("$users->find(1)['^'] }")?.tables, ["users"])
		XCTAssertEqual(context("$a = ['one' => 1, 'two' => 2]; $a['^'] }")?.keys, ["one", "two"])
		XCTAssertEqual(context("$a = ['one' => 1]; $a['^\n $b = 'x'; }")?.keys, ["one"])
		XCTAssertNil(context("$db->table('users', 'a^'); }"))
		XCTAssertNil(context("strlen('a^'); }"))
		XCTAssertEqual(context("$db->query('SELECT ^ FROM users'); }")?.sql?.caret, 7)
	}

	// MARK: Check

	private func problems(_ sql: String, dialect: SQLStatements.Dialect = .mysql) async -> [String] {
		let schema = ["users": ["id", "name", "status"], "orders": ["id", "user_id", "total"]]
		let bytes = Array(sql.replacingOccurrences(of: "¤", with: "\u{1}").utf8)
		return await SQLCheck.problems(in: bytes, tables: schema.keys.sorted().map { SchemaTable(name: $0) }, created: ["temporary"],
		                               dialect: dialect) { table in
			(schema[table.name] ?? []).map { SchemaColumn(name: $0, type: "int", notNull: true, primaryKey: false) }
		}.map { problem in
			XCTAssertEqual(String(decoding: bytes[problem.range], as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "`\"")), problem.name)
			return switch problem.kind {
			case .unknownTable: "table " + problem.name
			case .unknownColumn(let table): (table ?? "?") + "." + problem.name
			}
		}
	}

	func testUnknownNames() async {
		let cases: [(String, [String])] = [
			("SELECT * FROM user", ["table user"]),
			("SELECT u.nam, u.id FROM users u JOIN orders AS o ON o.user = u.id", ["users.nam", "orders.user"]),
			("SELECT id FROM users WHERE nme = 1 ORDER BY naem", ["users.nme", "users.naem"]),
			("SELECT 1 FROM users, orders WHERE totl IN (1)", ["?.totl"]),
			("INSERT INTO users (id, nmae) VALUES (1, 2) ON DUPLICATE KEY UPDATE naame = VALUES(name)", ["users.nmae", "users.naame"]),
			("UPDATE users SET stat = 1 WHERE `idd` = 2", ["users.stat", "users.idd"]),
			("DELETE FROM users WHERE x NOT IN (1)", ["users.x"]),
		]
		for (sql, expected) in cases {
			let found = await problems(sql)
			XCTAssertEqual(found, expected, sql)
		}
	}

	/// What cannot be told is left alone.
	func testUncertainNames() async {
		for sql in [
			"SELECT count(*) AS total_count, max(id) top FROM users HAVING total_count > 1 AND top > 2 ORDER BY top",
			"WITH recent AS (SELECT id FROM orders) SELECT r.x FROM recent r WHERE y = 1",
			"SELECT x.a FROM (SELECT id AS a FROM users) x WHERE a = 1 ORDER BY b",
			"SELECT * FROM ¤¤ WHERE a = 1", "SELECT u.id FROM users u JOIN ?name ON x = 1 WHERE ?name = 1", "SELECT ¤¤.x, u¤.y FROM users u¤ WHERE z¤ = 1", "SELECT * FROM users ¤¤¤ WHERE users.id = ¤¤",
			"SELECT * FROM other.users WHERE a = 1", "SELECT * FROM temporary WHERE a = 1", "SELECT EXTRACT(YEAR FROM name) FROM users WHERE 1 = 1",
			"SELECT id FROM users WHERE id = :id AND name = \"abc\" AND status = @x FOR UPDATE", "SELECT id INTO @a FROM users",
			"SELECT u.id FROM users u WHERE EXISTS (SELECT 1 FROM orders o WHERE o.user_id = u.id AND total > 1)",
			"CREATE TABLE new (a int)", "SELECT id FROM users WHERE name = 'x = y'", "SELECT 1",
			"SELECT CASE WHEN id = 1 THEN 2 END kind FROM users ORDER BY kind",
		] {
			let found = await problems(sql)
			XCTAssertEqual(found, [], sql)
		}
		XCTAssertEqual(SQLCheck.created(in: Array("CREATE TEMPORARY TABLE IF NOT EXISTS Ranks (a int)".utf8)), ["ranks"])
	}

	func testStatementsOfFiles() {
		let found = SQLCheck.statements(inFile: "SELECT 1;\n-- note\nSELECT 'a;b' FROM users;\n", dialect: .mysql)
		XCTAssertEqual(found.count, 2)
		XCTAssertEqual(found.last.map { String(decoding: $0.sql, as: UTF8.self).contains("'a;b' FROM users") }, true)
		XCTAssertGreaterThan(found.last?.start ?? 0, 8)
		XCTAssertTrue(SQLCheck.statements(inFile: "SELECT 1; /* x */ ALTER TABLE users ADD a int;", dialect: .mysql).isEmpty)
	}

	/// Clauses that only look like a list of tables.
	func testReferences() {
		let analysis = SQLCompletion.analyze("INSERT INTO a (b) VALUES (1) ON DUPLICATE KEY UPDATE b = 1", caret: 58, dialect: .mysql)
		XCTAssertEqual(analysis?.references.map(\.name), ["a"])
	}
}

/// Statements of PHP code against running servers, set the same way as for `MySQLSessionTests` and `PostgresSessionTests`.
final class PHPSQLServerTests: XCTestCase {
	func testMySQL() async throws {
		try await check(server("MINORIDE_MYSQL"), .mysql) { try await MySQLSession.open($0, writable: true) }
	}

	func testPostgreSQL() async throws {
		try await check(server("MINORIDE_POSTGRES"), .postgresql) { try await PostgresSession.open($0, writable: true) }
	}

	private func server(_ name: String) throws -> ServerOptions {
		let parts = ProcessInfo.processInfo.environment[name]?.components(separatedBy: "|") ?? []
		try XCTSkipUnless(parts.count == 4, "No server configured")
		return ServerOptions(host: "127.0.0.1", port: Int(parts[0]) ?? 0, user: parts[1], password: parts[2], database: parts[3])
	}

	private func check(_ options: ServerOptions, _ dialect: SQLStatements.Dialect, open: (ServerOptions) async throws -> any DatabaseSession) async throws {
		let session = try await open(options)
		defer { session.close() }
		let isMySQL = dialect == .mysql, slash = isMySQL ? #"\\\\"# : #"\\"#
		_ = try await session.run("""
		DROP TABLE IF EXISTS php_orders; DROP TABLE IF EXISTS php_users;
		CREATE TABLE php_users (id INT PRIMARY KEY, name VARCHAR(40) NOT NULL, status VARCHAR(10), created TIMESTAMP NULL);
		CREATE TABLE php_orders (id INT PRIMARY KEY, user_id INT NOT NULL, total INT NOT NULL);
		INSERT INTO php_users (id, name, status) VALUES (1, 'O''Neil', 'new'), (2, 'xy', 'old'), (3, 'a\(isMySQL ? "\\" : "")\\b', 'old');
		INSERT INTO php_orders VALUES (1, 1, 10), (2, 1, 20), (3, 2, 5);
		""", limit: 1)
		let tables = try await session.tables()
		var columns: [String: [SchemaColumn]] = [:]
		for table in tables where table.name.hasPrefix("php_") { columns[table.name] = try await session.columns(of: table) }

		/// Each statement as PHP code, the values to fill in and the first column of the result. Nil for
		/// one with an unknown name: the check and the server have to agree.
		var cases: [(code: String, values: [String], rows: [String]?)] = [
			("'SELECT id FROM php_users WHERE name = ?'", ["O'Neil"], ["1"]),
			(#"'SELECT id FROM php_users WHERE name = \'xy\''"#, [], ["2"]),
			(#""SELECT id FROM php_users WHERE name LIKE 'x%'""#, [], ["2"]),
			("'SELECT id FROM php_users WHERE name = :name'", [#"a\b"#], ["3"]),
			("'SELECT id FROM php_users WHERE name = \\'a" + slash + "b\\''", [], ["3"]),
			(#""SELECT u.id FROM php_users u JOIN php_orders o ON o.user_id = u.id WHERE o.total > $min ORDER BY o.id""#, ["7"], ["1", "1"]),
			("'SELECT id FROM php_users WHERE id IN (?) ' . 'ORDER BY id ' . $way", ["1, 2", "DESC"], ["2", "1"]),
			("<<<SQL\n\tSELECT count(*) AS c -- it's a comment?\n\tFROM php_orders\n\tGROUP BY user_id\n\tHAVING count(*) > ?\n\tSQL", ["1"], ["2"]),
			("sprintf('SELECT max(total) FROM %s WHERE user_id = %d', $t, 1)", ["php_orders", "1"], ["20"]),
			("'WITH big AS (SELECT user_id FROM php_orders WHERE total > 9) SELECT DISTINCT b.user_id FROM big b'", [], ["1"]),
			("'SELECT EXTRACT(YEAR FROM created) FROM php_users WHERE id = 1'", [], ["null"]),
			("'SELECT id FROM php_users u WHERE EXISTS (SELECT 1 FROM php_orders o WHERE o.user_id = u.id AND total = 5)'", [], ["2"]),
			("'SELECT id FROM php_users WHERE nme = 1'", [], nil),
			("'SELECT u.id FROM php_users u JOIN php_orders o ON o.usr_id = u.id'", [], nil),
			("'SELECT 1 FROM php_user'", [], nil),
			("'UPDATE php_users SET stats = 1 WHERE id = 1'", [], nil),
			("'INSERT INTO php_orders (id, user, total) VALUES (9, 1, 1)'", [], nil),
			("'DELETE FROM php_orders WHERE usr_id = 1'", [], nil),
		]
		cases += [("'SELECT id FROM ?name WHERE status = ? ORDER BY ?order LIMIT ?'", ["php_users", "old", "id DESC", "1"], ["3"])]
		cases += isMySQL ? [
			(#"'SELECT `id` FROM `php_users` WHERE `name` REGEXP \'^\\\\w{2}$\''"#, [], ["2"]),
			("'INSERT INTO php_orders (id, user_id, total) VALUES (3, 2, 5) ON DUPLICATE KEY UPDATE total = VALUES(total)'", [], []),
			("'SELECT id FROM php_users ORDER BY id LIMIT 1, 1'", [], ["2"]),
			("'SELECT id FROM php_users WHERE `idd` = 1'", [], nil),
		] : [
			(#"'SELECT "id" FROM "php_users" WHERE name ~ \'^\w{2}$\''"#, [], ["2"]),
			("'SELECT id::text FROM php_users WHERE id = :id'", ["2"], ["2"]),
			("'INSERT INTO php_orders (id, user_id, total) VALUES (3, 2, 5) ON CONFLICT (id) DO UPDATE SET total = excluded.total RETURNING id'", [], ["3"]),
			("'SELECT id FROM php_users WHERE name ILIKE ? ORDER BY id LIMIT 1 OFFSET 0'", ["X%"], ["2"]),
			("'SELECT id FROM public.php_users WHERE ctid IS NOT NULL ORDER BY id FETCH FIRST 1 ROWS ONLY'", [], ["1"]),
			("'SELECT id FROM php_users WHERE name = ?'", ["5"], []),
			(#"'SELECT id FROM php_users WHERE jsonb_build_object(name, 1) ?? \'xy\''"#, [], ["2"]),
			("'SELECT count(*) FILTER (WHERE total > 5) FROM php_orders'", [], ["2"]),
			("'SELECT DISTINCT ON (user_id) id FROM php_orders ORDER BY user_id, id'", [], ["1", "3"]),
			(#"'SELECT id FROM php_users WHERE "idd" = 1'"#, [], nil),
		]
		for (code, values, rows) in cases {
			let source = Array(("<?php q(" + code + ");").utf8)
			guard let statement = PHPEmbeddedSQL.all(in: PHPParser.parse(source)).first else {
				XCTFail("not recognized: " + code)
				continue
			}
			let problems = await SQLCheck.problems(in: statement.sql, tables: tables, dialect: dialect) { columns[$0.name] ?? [] }
			XCTAssertEqual(problems.isEmpty, rows != nil, "\(problems) \(code)")
			let blanks = statement.blanks(in: source, dialect: dialect)
			XCTAssertEqual(blanks.count, values.count, code)
			let sql = statement.filled(blanks, with: values, dialect: dialect)
			do {
				let result = try await session.run(sql, limit: 10)
				XCTAssertEqual(result.rows.compactMap(\.first).map(Self.text), rows, sql)
			} catch {
				if rows != nil { XCTFail("\(error) \(sql)") }
			}
		}
	}

	private static func text(_ value: DatabaseValue) -> String {
		switch value {
		case .null: "null"
		case .integer(let number): String(number)
		case .text(let text): text
		default: "\(value)"
		}
	}
}
