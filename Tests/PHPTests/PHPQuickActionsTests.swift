import XCTest
@testable import MinorIDE

final class PHPQuickActionsTests: XCTestCase {
	private let contract = """
	<?php
	namespace App\\Model;

	interface Repository
	{
		public function find(int $id): ?array;
	}
	"""

	private func actions(_ code: String, at marker: String) -> [PHPQuickActions.Action] {
		let index = PHPIndex()
		index.update("app/Model/Repository.php", source: Array(contract.utf8))
		let offset = Array(code.utf8).firstIndex(of: Array(marker.utf8)[0]) ?? 0
		let source = Array(code.replacingOccurrences(of: marker, with: "").utf8)
		return PHPQuickActions.actions(at: offset, in: source, path: "app/Users.php", index: index,
		                               unknownNames: false) { _ in Array(self.contract.utf8) }
	}

	private func applied(_ action: PHPQuickActions.Action, to code: String) -> String {
		var bytes = Array(code.utf8)
		for edit in action.edits.reversed() { bytes.replaceSubrange(edit.range, with: Array(edit.text.utf8)) }
		return String(decoding: bytes, as: UTF8.self)
	}

	func testGeneratesConstructorAccessorsAndMissingMethods() {
		let code = """
		<?php
		namespace App;

		class Users implements \\App\\Model\\Repository
		{
			private ?string $name;
		|}
		"""
		let found = actions(code, at: "|")
		XCTAssertEqual(found.map(\.kind), [.generate, .generate, .generate])
		let plain = code.replacingOccurrences(of: "|", with: "")
		XCTAssertTrue(applied(found[0], to: plain).contains("public function __construct(?string $name)\n\t{\n\t\t$this->name = $name;"))
		XCTAssertTrue(applied(found[1], to: plain).contains("public function getName(): ?string"))
		XCTAssertTrue(applied(found[2], to: plain).contains("public function find(int $id): ?array\n\t{\n\t\tthrow new \\LogicException"))
	}

	func testImportGoesAfterTheNamespace() {
		let source = Array("<?php\nnamespace App;\n\nclass A {}\n".utf8)
		let position = PHPQuickActions.importPosition(in: source)
		XCTAssertEqual(position?.offset, "<?php\nnamespace App;\n".utf8.count)
		XCTAssertEqual(position?.alone, true)
	}
}
