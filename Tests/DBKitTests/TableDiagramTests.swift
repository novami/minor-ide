import AppKit
import XCTest
@testable import MinorIDE

final class TableDiagramTests: XCTestCase {
	/// Tables the diagram is checked with, the same for each database.
	static let sql = """
	CREATE TABLE d_author (id INTEGER NOT NULL PRIMARY KEY, name VARCHAR(20) NOT NULL);
	CREATE TABLE d_book (id INTEGER NOT NULL, part INTEGER NOT NULL, author INTEGER, PRIMARY KEY (id, part), FOREIGN KEY (author) REFERENCES d_author (id));
	CREATE TABLE d_loan (book INTEGER, part INTEGER, before_id INTEGER, id INTEGER NOT NULL PRIMARY KEY,
		CONSTRAINT d_loan_a FOREIGN KEY (book, part) REFERENCES d_book (id, part), CONSTRAINT d_loan_b FOREIGN KEY (before_id) REFERENCES d_loan (id));
	CREATE VIEW d_names AS SELECT name FROM d_author;
	"""
	static let drop = "DROP VIEW IF EXISTS d_names; DROP TABLE IF EXISTS d_loan; DROP TABLE IF EXISTS d_book; DROP TABLE IF EXISTS d_author;"

	static func check(_ session: any DatabaseSession) async throws {
		_ = try await session.run(drop, limit: 1)
		_ = try await session.run(sql, limit: 1)
		let found = try await session.structures().filter { $0.table.name.hasPrefix("d_") }
		XCTAssertEqual(found.map(\.table.name).sorted(), ["d_author", "d_book", "d_loan"])
		let tables = Dictionary(uniqueKeysWithValues: found.map { ($0.table.name, $0) })
		XCTAssertEqual(tables["d_author"]?.columns.map(\.name), ["id", "name"])
		XCTAssertEqual(tables["d_author"]?.columns.map(\.primaryKey), [true, false])
		XCTAssertEqual(tables["d_author"]?.columns.last?.notNull, true)
		XCTAssertEqual(tables["d_book"]?.columns.map(\.primaryKey), [true, true, false])
		XCTAssertEqual(tables["d_book"]?.keys, [.init(columns: ["author"], target: "d_author", targetColumns: ["id"])])
		XCTAssertEqual(tables["d_loan"]?.keys.sorted { $0.columns.count > $1.columns.count }, [
			.init(columns: ["book", "part"], target: "d_book", targetColumns: ["id", "part"]), .init(columns: ["before_id"], target: "d_loan", targetColumns: ["id"]),
		])
		// The same columns as when read table by table.
		for one in found {
			let columns = try await session.columns(of: one.table)
			XCTAssertEqual(columns, one.columns)
		}
		_ = try await session.run(drop, limit: 1)
	}

	func testReadsSQLite() async throws {
		let path = FileManager.default.temporaryDirectory.appendingPathComponent("diagram-" + UUID().uuidString)
		try Data().write(to: path)
		defer { try? FileManager.default.removeItem(at: path) }
		let session = try await SQLiteSession.open(path: path.path, writable: true)
		defer { session.close() }
		try await Self.check(session)
		// The target is written in another case and names no column.
		_ = try await session.run("CREATE TABLE Dog (id INTEGER PRIMARY KEY); CREATE TABLE toy (dog INTEGER REFERENCES DOG)", limit: 1)
		let toy = try await session.structures().first { $0.table.name == "toy" }
		XCTAssertEqual(toy?.keys, [.init(columns: ["dog"], target: "Dog", targetColumns: [])])
	}

	func testReferencedTablesStandLeftAndNothingOverlaps() {
		// 2 → 1 → 0, a circle 3 ⇄ 4, one referring to itself, many to one, and single ones.
		var links = [(from: 2, to: 1), (from: 1, to: 0), (from: 3, to: 4), (from: 4, to: 3), (from: 5, to: 5), (from: 0, to: 99)]
		links += (10..<60).map { (from: $0, to: 6) }
		let sizes = (0..<90).map { (at: Int) -> CGSize in
			let width = 130 + at * 37 % 150, height = 40 + at * 53 % 300
			return CGSize(width: width, height: height)
		}
		let origins = DiagramLayout.origins(sizes, links: links)
		XCTAssertLessThan(origins[0].x, origins[1].x)
		XCTAssertLessThan(origins[1].x, origins[2].x)
		XCTAssertTrue((10..<60).allSatisfy { origins[$0].x > origins[6].x })
		let frames = zip(origins, sizes).map { CGRect(origin: $0, size: $1) }
		for (at, one) in frames.enumerated() {
			XCTAssertGreaterThanOrEqual(min(one.minX, one.minY), DiagramLayout.margin)
			for other in frames[..<at] { XCTAssertFalse(one.intersects(other), "\(one) \(other)") }
		}
		XCTAssertEqual(DiagramLayout.origins([], links: []), [])
	}

	func testManyTablesAreLaidOutQuickly() {
		// 3000 tables, each refers to three others, in circles too.
		let count = 3000, sizes = Array(repeating: CGSize(width: 200, height: 200), count: count)
		let links = (0..<count).flatMap { at in [7, 131, 977].map { (from: at, to: (at * $0 + 1) % count) } }
		let start = Date()
		XCTAssertEqual(DiagramLayout.origins(sizes, links: links).count, count)
		XCTAssertLessThan(Date().timeIntervalSince(start), 5)
	}

	@MainActor func testViewFindsMovesAndExports() throws {
		func table(_ name: String, _ columns: [String], _ keys: [TableStructure.ForeignKey] = []) -> TableStructure {
			TableStructure(table: SchemaTable(name: name), columns: columns.map { SchemaColumn(name: $0, type: "int", notNull: true, primaryKey: $0 == "id") }, keys: keys)
		}
		let tables = [table("author", ["id", "name"]), table("book", ["id", "author_id", "title"], [.init(columns: ["author_id"], target: "author", targetColumns: [])]),
		              table("lost", ["x"], [.init(columns: ["x"], target: "missing", targetColumns: ["id"])])]
		let view = TableDiagramView()
		XCTAssertTrue(view.show(tables, keysOnly: false))
		XCTAssertFalse(view.show(tables, keysOnly: false))
		let size = view.contentSize
		view.find("BOO")
		XCTAssertEqual(view.selectedTable?.name, "book")
		view.move(-1, 0)
		XCTAssertEqual(view.selectedTable?.name, "author")
		view.find("o", next: true)
		XCTAssertEqual(view.selectedTable?.name, "book")
		XCTAssertTrue(view.show(tables, keysOnly: true))
		XCTAssertEqual(view.selectedTable?.name, "book")
		XCTAssertLessThan(view.contentSize.height, size.height)
		XCTAssertEqual(view.pdf().prefix(4), Data("%PDF".utf8))
		XCTAssertEqual(view.accessibilityChildren()?.count, 3)
	}
}
