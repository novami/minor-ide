import XCTest
@testable import MinorIDE

final class MigrationSchemaTests: XCTestCase {
	private func schema(_ files: String..., fallback: SQLStatements.Dialect = .mysql) -> MigrationSchema {
		MigrationSchema(folder: "db", files: files.enumerated().map { ("db/\($0 + 1).sql", $1) }, fallback: fallback)
	}

	private func columns(_ schema: MigrationSchema, _ table: String) -> [String] {
		schema.structures.first { $0.table.displayName == table }?.columns.map {
			$0.name + " " + $0.type + ($0.notNull ? " !" : "") + ($0.primaryKey ? " PK" : "")
		} ?? []
	}

	func testAppliesChangesInOrder() {
		let first = """
		-- people; and more
		CREATE TABLE `users` (
			`id` INT(11) UNSIGNED NOT NULL AUTO_INCREMENT,
			`name` varchar(20) CHARACTER SET utf8 NOT NULL COMMENT 'a, (b); c',
			`kind` ENUM('A','b') DEFAULT 'A', price DECIMAL(10, 2) NOT NULL,
			total int GENERATED ALWAYS AS (price * 2) VIRTUAL,
			PRIMARY KEY (`id`), UNIQUE KEY `n` (`name`(10)), KEY kind (kind)
		) ENGINE=InnoDB;
		CREATE TABLE posts (id int PRIMARY KEY, user_id int unsigned, CONSTRAINT p_u FOREIGN KEY (user_id) REFERENCES users (id) ON DELETE CASCADE);
		"""
		let second = """
		ALTER TABLE users ADD COLUMN mail text NULL AFTER name, ADD (a int, b int), DROP COLUMN kind, MODIFY price int, DROP INDEX n;
		ALTER TABLE users CHANGE a first_name varchar(5) NOT NULL FIRST, DROP b, RENAME COLUMN total TO sum;
		RENAME TABLE posts TO articles;
		ALTER TABLE articles ADD COLUMN IF NOT EXISTS id text, ADD parent int, ADD FOREIGN KEY (parent) REFERENCES articles (id);
		CREATE TABLE old (id int); DROP TABLE IF EXISTS old;
		CREATE TEMPORARY TABLE t (id int); ALTER TABLE t ADD x int; DROP TEMPORARY TABLE t;
		CREATE OR REPLACE VIEW names AS SELECT name FROM users;
		INSERT INTO users (name) VALUES ('CREATE TABLE x (id int);');
		"""
		let found = schema(first, second)
		XCTAssertEqual(found.dialect, .mysql)
		XCTAssertTrue(found.isComplete)
		XCTAssertEqual(found.tables.map(\.name), ["articles", "users", "names"])
		XCTAssertEqual(columns(found, "users"), [
			"first_name varchar(5) !", "id int(11) unsigned ! PK", "name varchar(20) !", "mail text", "price int", "sum int",
		])
		XCTAssertEqual(columns(found, "articles"), ["id int ! PK", "user_id int unsigned", "parent int"])
		XCTAssertEqual(found.structures[0].keys, [
			.init(columns: ["user_id"], target: "users", targetColumns: ["id"]), .init(columns: ["parent"], target: "articles", targetColumns: ["id"]),
		])
		// The place leads to the last definition.
		let place = found.place(of: found.structures[1].table, column: "first_name")
		XCTAssertEqual(place?.path, "db/2.sql")
		XCTAssertEqual(place.map { String(decoding: Array(second.utf8)[$0.range], as: UTF8.self) }, "first_name")
		XCTAssertEqual(found.place(of: found.structures[1].table, column: nil)?.path, "db/1.sql")
	}

	func testReadsPostgreSQL() {
		let found = schema("""
		CREATE TABLE public.users (id BIGSERIAL PRIMARY KEY, key text, created TIMESTAMP(6) WITH TIME ZONE NOT NULL, tags character varying(5)[]);
		CREATE TABLE app.notes (id int, user_id bigint REFERENCES users, "Text" text);
		ALTER TABLE ONLY users ALTER COLUMN key TYPE varchar(5) USING key::varchar, ALTER key SET NOT NULL;
		ALTER TABLE app.notes DROP CONSTRAINT notes_user_id_fkey, RENAME "Text" TO body;
		DO $$ BEGIN PERFORM 1; END $$;
		""")
		XCTAssertEqual(found.dialect, .postgresql)
		XCTAssertEqual(columns(found, "users"), ["id bigserial ! PK", "key varchar(5) !", "created timestamp(6) with time zone !", "tags character varying(5)[]"])
		XCTAssertEqual(columns(found, "app.notes"), ["id int", "user_id bigint", "body text"])
		XCTAssertEqual(found.structures.first { $0.table.name == "notes" }?.keys, [])
		XCTAssertTrue(found.isComplete)
	}

	func testTellsWhatIsNotCertain() {
		func certain(_ schema: MigrationSchema, _ name: String) -> Int {
			schema.tables.first { $0.name == name }.map { schema.certainColumns(of: $0).count } ?? -1
		}
		let base = "CREATE TABLE a (id int); CREATE TABLE b (id int);"
		XCTAssertEqual(certain(schema(base), "a"), 1)
		// One table with a change that is not understood.
		let odd = schema(base, "ALTER TABLE a FROBNICATE x;")
		XCTAssertEqual([certain(odd, "a"), certain(odd, "b")], [0, 1])
		XCTAssertEqual(schema(base, "CREATE TABLE c (id int) AS SELECT * FROM a").tables.map { $0.name }, ["a", "b", "c"])
		XCTAssertEqual(certain(schema(base, "CREATE TABLE c (id int) AS SELECT * FROM a"), "c"), 0)
		// Any table.
		XCTAssertEqual(certain(schema(base, "SET @s = 'ALTER TABLE a ADD b int'; PREPARE p FROM @s; EXECUTE p;"), "b"), 0)
		// A table from before the migrations.
		let late = schema(base, "ALTER TABLE users ADD mail text;")
		XCTAssertFalse(late.isComplete)
		XCTAssertEqual(late.structures.first { $0.table.name == "users" }?.columns.map(\.name), ["mail"])
		XCTAssertEqual(certain(late, "users"), 0)
	}

	func testReportsOnlyWhatTheMigrationsRuleOut() async {
		func reported(_ schema: MigrationSchema, _ sql: String) async -> [String] { await schema.problems(inAll: [(0, Array(sql.utf8))]).map(\.name) }
		let base = "CREATE TABLE a (id int); CREATE TABLE b (id int); CREATE VIEW v AS SELECT 1 AS x;"
		var found = await reported(schema(base), "SELECT a.id, a.x FROM a JOIN c ON c.id = a.id")
		XCTAssertEqual(found.sorted(), ["c", "x"])
		found = await reported(schema(base), "SELECT v.y FROM v JOIN sqlite_master JOIN schema_migrations")
		XCTAssertEqual(found, [])
		// `c` may be from before the migrations, `a` has columns that they do not create.
		found = await reported(schema(base, "ALTER TABLE z ADD x int; CREATE INDEX i ON a (id, other);"), "SELECT a.x, b.x FROM a JOIN b JOIN c")
		XCTAssertEqual(found, ["x"])
	}

	/// The way SQLite changes a table: a new one takes the place of the old.
	func testKeepsKeysOfARebuiltTable() {
		let found = schema("CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT); CREATE TABLE posts (user_id int REFERENCES users (id)); CREATE TABLE tags (post int REFERENCES gone (id));",
		                   "CREATE TABLE users_new (id INTEGER PRIMARY KEY, name text); DROP TABLE users; ALTER TABLE users_new RENAME TO users;")
		XCTAssertEqual(found.dialect, .sqlite)
		XCTAssertEqual(found.structures.map(\.table.name), ["posts", "tags", "users"])
		XCTAssertEqual(found.structures.map(\.keys.count), [1, 0, 0])
	}

	/// Unfinished statements are read too.
	func testReadsAnyPartOfAFile() {
		let text = "CREATE TABLE `a` (id int(10) NOT NULL, b enum('x','y'), KEY k (id), FOREIGN KEY f (id) REFERENCES b (id)) ENGINE=x; /*!50001 CREATE VIEW v AS SELECT 1 */; ALTER TABLE a ADD (c int), CHANGE b d int AFTER id, RENAME TO z; DROP TABLE a, z;"
		for end in 0...text.utf8.count { _ = schema(String(decoding: text.utf8.prefix(end), as: UTF8.self)) }
		for start in 0...text.utf8.count { _ = schema(String(decoding: text.utf8.dropFirst(start), as: UTF8.self)) }
	}

	func testFindsFiles() {
		let files = ["db/migrations/10.sql", "db/migrations/2.sql", "db/migrations/2.down.sql", "db/migrations/old/1.sql", "tests/1.sql", "tests/2.sql", "tests/3.sql", "tests/4.sql",
		             "dump.sql", "data/1.sql", "data/2.sql", "data/3.sql", "data/4.sql"]
		XCTAssertEqual(MigrationSchema.folder(in: files) { !$0.hasPrefix("data/") }, "db/migrations")
		XCTAssertNil(MigrationSchema.folder(in: ["dump.sql", "a.txt"]) { _ in true })
		XCTAssertEqual(MigrationSchema.files(of: "db/migrations", in: files), ["db/migrations/2.sql", "db/migrations/10.sql"])
		// The part that takes changes back is not read.
		XCTAssertEqual(schema("-- +goose Up\nCREATE TABLE a (id int);\n-- +goose Down\nDROP TABLE a;").tables.count, 1)
		XCTAssertEqual(schema("-- migrate:up\nCREATE TABLE a (id int);\r\n-- migrate:down\r\nDROP TABLE a;").tables.count, 1)
	}
}
