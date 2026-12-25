import XCTest
@testable import MinorIDE

/// Rows of `Nette\Database` with the columns and keys of the open connection.
final class PHPDatabaseRowsTests: XCTestCase {
	private let library = """
	<?php
	namespace Nette\\Utils { class DateTime extends \\DateTime {} }
	namespace { class DateTime { public function format(string $format): string {} } class DateInterval { public int $h; } }
	namespace Nette\\Database {
		class Row {}
		class ResultSet implements \\Iterator { public function fetch(): ?Row {} /** @return Row[] */ public function fetchAll(): array {} public function current(): Row|false|null {} }
		class Explorer {
			public function table(string $table): Table\\Selection {}
			public function query(string $sql, ...$params): ResultSet {}
			public function fetch(string $sql, ...$params): ?Row {}
			public function fetchAll(string $sql, ...$params): array {}
		}
	}
	namespace Nette\\Database\\Table {
		class ActiveRow { public function ref(string $key, ?string $column = null): ?self {} public function related(string $key): GroupedSelection {} }
		/** @template T of ActiveRow
		 * @implements \\Iterator<T> */
		class Selection implements \\Iterator {
			/** @return static<T> */ public function where($c): static {}
			/** @return static<T> */ public function select($c): static {}
			/** @return ?T */ public function fetch(): ?ActiveRow {}
		}
		class GroupedSelection extends Selection {}
	}
	namespace {
		function array_map(?callable $callback, array $array, array ...$arrays): array {}
		class Books {
			public function __construct(private Nette\\Database\\Explorer $db) {}
			public function find(int $id): ?Nette\\Database\\Row { return $this->db->fetch('SELECT id, created FROM books WHERE id = ?', $id); }
			public function both(): Nette\\Database\\Row { $this->db->fetch('SELECT * FROM users'); return $this->db->fetch('SELECT * FROM books'); }
		}
	}
	"""

	private let database = {
		func column(_ name: String, _ type: String = "int", key: Bool = false) -> SchemaColumn { SchemaColumn(name: name, type: type, notNull: key, primaryKey: key) }
		func key(_ column: String, _ target: String) -> TableStructure.ForeignKey { .init(columns: [column], target: target, targetColumns: ["id"]) }
		return PHPDatabase([
			TableStructure(table: SchemaTable(name: "users"), columns: [column("id", key: true), column("name", "varchar(50)"), column("born", "date")]),
			TableStructure(table: SchemaTable(name: "books"), columns: [
				column("id", key: true), column("author_id"), column("translatorId"), column("created", "timestamp(6) with time zone"), column("length", "time"),
			], keys: [key("author_id", "users"), key("translatorId", "users")]),
			TableStructure(table: SchemaTable(name: "book_tags"), columns: [column("book_id")], keys: [key("book_id", "books")]),
		], dialect: .mysql)
	}()

	private func index() -> PHPIndex {
		let index = PHPIndex()
		index.update("lib.php", source: Array(library.utf8))
		return index
	}

	/// The manager only says that it returns an array.
	func testRowsOfTemplates() {
		let files = [
			"app/Books.php": "<?php class Manager { private Nette\\Database\\Explorer $db; function all(): array { return $this->db->table('books')->where('x')->fetchAll(); } }",
			"app/BookPresenter.php": "<?php class BookPresenter { private Manager $manager; function renderList() { $this->template->books = $this->manager->all(); } }",
			"app/list.latte": "",
		].mapValues { Array($0.utf8) }
		let index = index()
		for (path, source) in files { index.update(path, source: source) }
		let owners = LatteOwners(navigation: LatteNavigation(files: Set(files.keys), index: index) { files[$0] }, database: database)
		let template = Array("{foreach $books as $book}{$book->".utf8)
		let found = LatteCode.proposals(at: template.count, template: template, path: "app/list.latte", index: index, database: database, given: owners.variables(of: "app/list.latte"))
		XCTAssertEqual(found.tables, ["books"])
	}

	func testRowsOfPlainArrays() {
		func returned(_ body: String) -> String? {
			let source = "<?php class A { private $db; function f($a): array { " + body + " } }"
			return PHPSymbolCollector.symbols(in: PHPParser.parse(Array(source.utf8)))[0].members.last?.type.withoutTemplates.text(static: "")
		}
		XCTAssertEqual(returned("if (!$a) { return []; } return $this->db->table('books')->where('x', $a)->fetchAll();"), "array<\\Nette\\Database\\Table\\ActiveRow>")
		XCTAssertEqual(returned("return $this->db->query('SELECT id FROM books WHERE id = ?', $a)->fetchAll();"), "array<\\Nette\\Database\\Row>")
		XCTAssertEqual(returned("return $this->db->fetchAll('SELECT id FROM books');"), "array<\\Nette\\Database\\Row>")
		for other in ["return $this->db->table('books')->fetchPairs('id');", "if ($a) { return [1]; } return $this->db->table('books')->fetchAll();", "return $a->fetchAll();", "return [];"] {
			XCTAssertNil(returned(other), other)
		}
	}

	private func marked(_ code: String) -> (offset: Int, source: [UInt8]) {
		var bytes = Array(("<?php function f(Nette\\Database\\Explorer $db, Books $books, Nette\\Database\\Table\\ActiveRow $row) { " + code + " }").utf8)
		let offset = bytes.firstIndex(of: UInt8(ascii: "^")) ?? 0
		bytes.remove(at: offset)
		return (offset, bytes)
	}

	/// The names offered, those of whole tables as `table.*`.
	private func offered(_ code: String, _ other: PHPDatabase? = nil, connected: Bool = true) -> [String] {
		let (offset, source) = marked(code)
		let found = PHPCompletion.proposals(at: offset, source: source, path: "main.php", index: index(), database: connected ? other ?? database : nil)
		return found.tables.map { $0 + ".*" } + found.items.filter { $0.kind == .property || $0.label == "format" }.map(\.label)
	}

	/// What a running server says about its tables, the same for each database.
	static func check(_ session: any DatabaseSession, _ dialect: SQLStatements.Dialect, moment: String) async throws {
		let drop = "DROP TABLE IF EXISTS r_books; DROP TABLE IF EXISTS r_users;"
		_ = try await session.run(drop, limit: 1)
		_ = try await session.run("""
		CREATE TABLE r_users (id INTEGER NOT NULL PRIMARY KEY, name VARCHAR(20) NOT NULL, born DATE, seen \(moment), changed TIMESTAMP(6) NULL, opens TIME);
		CREATE TABLE r_books (id INTEGER NOT NULL PRIMARY KEY, author_id INTEGER NOT NULL, FOREIGN KEY (author_id) REFERENCES r_users (id));
		""", limit: 1)
		let database = try await PHPDatabase(session.structures(), dialect: dialect)
		let classes = ["id", "name", "born", "seen", "changed", "opens"].map { name in
			database.column(name, of: "r_users").map { database.valueClass(of: $0) ?? "" } ?? "missing"
		}
		let date = "Nette\\Utils\\DateTime"
		XCTAssertEqual(classes, ["", "", date, date, date, dialect == .mysql ? "DateInterval" : date])
		XCTAssertEqual(database.references(from: "r_books").map(\.name), ["author"])
		XCTAssertEqual(database.references(from: "r_books").map(\.table), ["r_users"])
		XCTAssertEqual(database.related(to: "r_users").map(\.name), ["r_books"])

		let test = PHPDatabaseRowsTests()
		XCTAssertEqual(test.offered("$db->table('r_books')->fetch()->author->seen->^", database), ["format"])
		XCTAssertEqual(test.offered("$db->fetch('SELECT u.changed AS last FROM r_books b JOIN r_users u ON u.id = b.author_id')->last->^", database), ["format"])
		_ = try await session.run(drop, limit: 1)
	}

	func testTypesOfColumnsAndReferences() {
		let cases: [(String, [String])] = [
			("$db->table('books')->fetch()->created->^", ["format"]),
			("$db->table('books')->fetch()['created']->^", ["format"]),
			("$db->table('books')->fetch()->length->^", ["h"]),
			("$db->table('books')->fetch()->author_id->^", []),
			("$db->table('books')->fetch()->^", ["books.*", "author", "translator"]),
			("$db->table('books')->fetch()->author->^", ["users.*"]),
			("$db->table('books')->fetch()->author->born->^", ["format"]),
			("foreach ($db->table('books') as $b) { $b->ref('translator')->^ }", ["users.*"]),
			("$db->table('books')->fetch()->ref('users', 'author_id')->^", ["users.*"]),
			("foreach ($db->table('users')->fetch()->related('book') as $b) { $b->^ }", ["books.*", "author", "translator"]),
			("$db->table('books')->select('id, UPPER(name) AS title, author.born AS since')->fetch()->^", ["books.*", "id", "title", "since", "author", "translator"]),
			// Nothing is known about where it is from.
			("$row->created->^", []),
		]
		for (code, expected) in cases { XCTAssertEqual(offered(code), expected, code) }
	}

	func testRowsOfStatements() {
		let cases: [(String, [String])] = [
			("$db->fetch('SELECT * FROM books WHERE id = ?', 1)->^", ["books.*"]),
			("$db->fetch('SELECT * FROM books')->created->^", ["format"]),
			("foreach ($db->fetchAll('SELECT b.*, u.name AS author FROM books b JOIN users u ON u.id = b.author_id') as $b) { $b->^ }", ["books.*", "author"]),
			("foreach ($db->query('SELECT u.born day, COUNT(*) total, MAX(id) FROM users u GROUP BY 1') as $r) { $r->^ }", ["day", "total"]),
			("$db->query('SELECT u.born AS day FROM users u')->fetch()->day->^", ["format"]),
			("$db->query('SELECT born FROM books JOIN users')->fetchAll()[0]->born->^", ["format"]),
			("$db->fetch('SELECT NULL AS created, (SELECT born FROM users) AS x FROM books')->created->^", []),
			("$db->fetch(\"SELECT id, {$x}name, created FROM {$x}books\")->^", ["id", "created"]),
			("$books->find(1)->^", ["id", "created"]),
			("$books->find(1)->created->^", ["format"]),
			("$books->both()->^", ["books.*"]),
			("$db->fetch('UPDATE books SET id = 1')->^", []),
			// A row of a statement holds only values.
			("$db->fetch('SELECT * FROM books')->author->^", []),
		]
		for (code, expected) in cases { XCTAssertEqual(offered(code), expected, code) }
		XCTAssertEqual(offered("$db->fetch('SELECT id, name AS title FROM users')->^", connected: false), ["id", "title"])
	}

	func testRowsOfOtherMethodsAndParameters() {
		let source = """
		<?php
		use Nette\\Database\\Table\\ActiveRow;
		class Store {
			private const Table = 'users';
			public function __construct(private Nette\\Database\\Explorer $db, private Cache $cache) {}
			public function find(int $id): ?ActiveRow { return $this->cache->load($id, function () use ($id): ?ActiveRow { return $this->db->table('books')->fetch() ?: null; }); }
			public function user(): ActiveRow { return $this->db->table(self::Table)->fetch(); }
			/** @return ActiveRow[] */ public function all(): array { $all = []; foreach ($this->db->table('users') as $row) { $all[$row->id][] = $row; } return $all; }
			public function one(int $id): ?ActiveRow { return $this->all()[$id] ?? null; }
			public function either(bool $a): ActiveRow { if ($a) { return $this->db->table('users')->fetch(); } return $this->db->table('books')->fetch(); }
			public function loop(): ActiveRow { return $this->loop(); }
			public function fetch(int $id): ActiveRow { return $this->user(); }
			public function fetched(): ActiveRow { return $this->fetch(1); }
		}
		class Shop {
			public function __construct(private Store $store) {}
			public function require(int $id): ActiveRow { $book = $this->store->find($id); if (!$book) { throw new Exception; } return $book; }
			public function show() { $this->draw(1, $this->require(1)); $this->draw(row: $this->store->user(), size: 2); }
			private function draw(int $size, ActiveRow $row) { $row->^A; }
			private function other(ActiveRow $row) { $row->^B; }
			public function test() { CODE }
		}
		"""
		func tables(_ code: String, at mark: String = "^C") -> [String] {
			var text = source.replacingOccurrences(of: "CODE", with: code + "->^C;")
			let offset = text.range(of: mark).map { text[..<$0.lowerBound].replacingOccurrences(of: "^A", with: "").replacingOccurrences(of: "^B", with: "").utf8.count } ?? 0
			for one in ["^A", "^B", "^C"] { text = text.replacingOccurrences(of: one, with: "") }
			return PHPCompletion.proposals(at: offset, source: Array(text.utf8), path: "main.php", index: index(), database: database).tables
		}
		let cases = [
			"$this->store->find(1)": ["books"], "$this->store->user()": ["users"], "$this->store->all()[1]": ["users"], "$this->store->one(1)": ["users"],
			"$this->require(1)": ["books"], "$this->store->either(true)": [], "$this->store->loop()": [], "$this->store->fetched()": ["users"],
			"array_map(fn(ActiveRow $r) => $r, $this->store->all())[0]": ["users"],
		]
		for (code, expected) in cases { XCTAssertEqual(tables(code), expected, code) }
		// What the calls in the file give to the parameter.
		XCTAssertEqual(tables("$x", at: "^A").sorted(), ["books", "users"])
		XCTAssertEqual(tables("$x", at: "^B"), [])
	}

	func testDescriptionsOfColumns() {
		func described(_ code: String) -> [String] {
			let (offset, source) = marked(code)
			let found = PHPDefinition.rowMembers(at: offset, source: source, path: "main.php", index: index(), database: database)
			return PHPHover.markup(for: found)?.blocks.map { block in
				switch block {
				case .code(let text, _), .plain(let text), .markdown(let text): text
				}
			} ?? []
		}
		XCTAssertEqual(described("$db->table('users')->fetch()->na^me;"), ["name varchar(50)", "users"])
		XCTAssertEqual(described("$db->table('users')->fetch()['i^d'];"), ["id int NOT NULL PRIMARY KEY", "users"])
		XCTAssertEqual(described("$db->table('books')->fetch()->author_id^;"), ["author_id int", "books → users"])
		XCTAssertEqual(described("$db->table('books')->fetch()->auth^or;"), ["author_id int", "books → users"])
		XCTAssertEqual(described("$db->table('books')->fe^tch();"), [])
	}

	func testNamesLeadToTheDatabase() {
		func place(_ code: String) -> String? {
			let (offset, source) = marked(code)
			let found = PHPDefinition.schemaName(at: offset, source: source, path: "main.php", index: index(), database: database, dialect: .mysql)
			return found.map { $0.tables.map(\.name).joined(separator: ",") + ($0.column.map { "." + $0 } ?? "") }
		}
		let cases: [(String, String?)] = [
			("$db->table('us^ers');", "users"),
			("$db->table('books')->fetch()->author_^id;", "books.author_id"),
			("$db->table('books')->fetch()->auth^or;", "users"),
			("$db->table('books')->fetch()->ref('auth^or');", "users"),
			("$db->table('users')->fetch()->related('book_^tags');", "book_tags"),
			("$db->table('books')->where('id > ? AND crea^ted < ?', 1, 2);", "books.created"),
			("$db->table('books')->where('author.bo^rn', 1);", "users.born"),
			("$db->table('books')->where('auth^or.born', 1);", "users"),
			("$db->table('books')->where(['crea^ted' => 1]);", "books.created"),
			("$db->table('books')->where(['created' => 'i^d']);", nil),
			("$db->fetch('SELECT b.crea^ted FROM books b');", "books.created"),
			("$db->fetch('SELECT ^b.created FROM books b');", "books"),
			("$db->fetch('SELECT created FROM boo^ks');", "books"),
			("strlen('us^ers');", nil),
		]
		for (code, expected) in cases { XCTAssertEqual(place(code), expected, code) }
	}

	func testUsagesOfTablesAndColumns() {
		func column(_ name: String) -> SchemaColumn { SchemaColumn(name: name, type: "int", notNull: false, primaryKey: false) }
		let structures = [
			TableStructure(table: SchemaTable(name: "users"), columns: [column("id"), column("name")]),
			TableStructure(table: SchemaTable(name: "books"), columns: [column("id"), column("name"), column("author_id")],
			               keys: [.init(columns: ["author_id"], target: "users", targetColumns: ["id"])]),
		]
		let source = """
		<?php class Store {
			const Table = 'users'; const Other = 'users';
			function f(Nette\\Database\\Explorer $db) {
				$row = $db->table(self::Table)->where('name', 'users')->fetch();
				echo $row->name, $row['name'], $row->id, 'name';
				foreach ($db->table('books')->where('name = ? AND author.name = ?', 1, 2) as $book) { echo $book->name, $book->author->name; }
				$db->query('SELECT u.name, b.name FROM users u JOIN books b ON b.author_id = u.id');
				$db->table('users')->insert(['name' => 1]);
			}
		}
		"""
		let index = index()
		index.update("main.php", source: Array(source.utf8))
		func lines(_ table: String, _ column: String?) -> [String] {
			let search = PHPSchemaUsages(of: SchemaTable(name: table), column: column, in: structures, tables: structures.map(\.table), dialect: .mysql)
			return search.places(in: ["main.php"], index: index) { _ in Array(source.utf8) }.map { place in
				let before = Array(source.utf8)[..<Int(place.range.lowerBound)]
				return String(String(decoding: before, as: UTF8.self).suffix(8))
			}
		}
		XCTAssertEqual(lines("users", nil).count, 3) // the constant, the statement and `table('users')`
		XCTAssertEqual(lines("users", "name").count, 7)
		XCTAssertEqual(lines("books", "name").count, 3)
		XCTAssertEqual(lines("books", "author_id").count, 1)
		let search = PHPSchemaUsages(of: SchemaTable(name: "users"), column: nil, in: structures, tables: structures.map(\.table), dialect: .mysql)
		XCTAssertEqual(search.places(inSQL: "ALTER TABLE `users` ADD x int;\nSELECT 'users' FROM users;\nALTER TABLE b ADD FOREIGN KEY (a) REFERENCES users (id);").count, 3)
	}

	func testDescriptionsOfTables() {
		let columns = (0..<40).map { SchemaColumn(name: "c\($0)", type: "int", notNull: $0 == 0, primaryKey: $0 == 0) }
		XCTAssertEqual(SchemaDescription.table("t", Array(columns.prefix(2))), [.plain("t"), .code("c0 int NOT NULL PRIMARY KEY\nc1 int", language: "sql")])
		guard case .code(let text, _)? = SchemaDescription.table("t", columns).last else { return XCTFail("no columns") }
		XCTAssertEqual(text.split(separator: "\n").count, SchemaDescription.maxColumns + 1)
	}

	/// Generated code may give many variables to each other, which are read only for a while.
	func testManyVariablesGivenToEachOther() {
		let names = (0..<14).map { "$v\($0)" }
		let body = names.map { to in names.map { "\(to) = \($0);" }.joined() }.joined()
		let source = "<?php class A { function all(): Nette\\Database\\Table\\ActiveRow { \(body) return $v0; } }"
		let start = ContinuousClock.now
		_ = PHPSymbolCollector.symbols(in: PHPParser.parse(Array(source.utf8)))
		XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
	}

	func testRelatedTablesAndTemplates() {
		func related(_ code: String) -> [String] {
			let (offset, source) = marked(code)
			return PHPStringContext.find(at: offset, source: source, path: "main.php", index: index(), database: database)?.related.map(\.name) ?? []
		}
		XCTAssertEqual(related("$db->table('users')->fetch()->related('^');"), ["books.author_id", "books.translatorId"])
		XCTAssertEqual(related("$db->table('books')->fetch()->related('^');"), ["book_tags"])
		XCTAssertEqual(related("$db->table('books')->fetch()->ref('^');"), ["author", "translator"])

		let template = Array("{varType Nette\\Database\\Table\\ActiveRow $row}{var $b = $row->ref('books', 'id')}{$b->created}".utf8)
		let place = template.count - 3
		XCTAssertEqual(LatteCode.rowMembers(at: place, template: template, path: "a.latte", index: index(), database: database).map(\.column.name), ["created"])
	}
}
