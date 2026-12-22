import XCTest
@testable import MinorIDE

final class PHPFormatterTests: XCTestCase {
	private var root: URL!
	private let environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/bin:/usr/bin"]

	override func setUpWithError() throws {
		root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
		try FileManager.default.createDirectory(at: root.appendingPathComponent("vendor/bin"), withIntermediateDirectories: true)
	}

	override func tearDownWithError() throws {
		try FileManager.default.removeItem(at: root)
	}

	func testPlan() throws {
		let installed = { (name: String) in "/usr/local/bin/" + name }
		XCTAssertEqual(PHPFormatter.plan(root: root, which: installed),
		               .init(tool: .csFixer, binary: "/usr/local/bin/php-cs-fixer", configuration: nil))
		XCTAssertEqual(PHPFormatter.plan(root: root) { $0 == "dresscode" ? "/d" : nil },
		               .init(tool: .dressCode, binary: "/d", configuration: nil))
		XCTAssertNil(PHPFormatter.plan(root: root) { _ in nil })
		try write(".php-cs-fixer.dist.php", "")
		let own = try script("php-cs-fixer", "exit 0")
		XCTAssertEqual(PHPFormatter.plan(root: root, which: installed),
		               .init(tool: .csFixer, binary: own, configuration: ".php-cs-fixer.dist.php"))
		try write("dresscode.neon", "")
		XCTAssertEqual(PHPFormatter.plan(root: root, which: installed)?.tool, .dressCode)
		// A configured tool that is missing is not replaced by another one.
		XCTAssertNil(PHPFormatter.plan(root: root) { _ in nil })
	}

	func testCreatedConfigurationIsFoundAndNeverReplaced() throws {
		try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
		let file = try PHPFormatter.Tool.csFixer.createConfiguration(in: root, isNette: false, usesTabs: true)
		let text = try String(contentsOf: file, encoding: .utf8)
		XCTAssertTrue(text.contains("PhpCsFixer\\Finder::create()\n    ->in([__DIR__ . '/app'])"), text)
		XCTAssertTrue(text.contains(#"->setIndent("\t")"#), text)
		XCTAssertEqual(PHPFormatter.configuration(in: root)?.tool, .csFixer)
		XCTAssertThrowsError(try PHPFormatter.Tool.csFixer.createConfiguration(in: root, isNette: false, usesTabs: false))
		XCTAssertEqual(PHPFormatter.Tool.dressCode.configuration(for: root, isNette: true, usesTabs: true),
		               "use:\n\t- nette\n\npaths:\n\t- app\n\nexcludePaths:\n\t- vendor\n\t- temp\n")
	}

	func testDressCode() throws {
		let binary = try script("dresscode", #"case "$*" in *--skip-excluded*) cat;; *) printf 'a\r\n'; cat;; esac"#)
		let plan = PHPFormatter.Plan(tool: .dressCode, binary: binary, configuration: "dresscode.neon")
		XCTAssertEqual(format("b\n", plan), .success("a\nb\n"))
		XCTAssertEqual(format("b\n", plan, onSave: true), .success("b\n"))
		let broken = PHPFormatter.Plan(tool: .dressCode, binary: try script("broken", "echo 'Syntax error' >&2; exit 1"), configuration: nil)
		XCTAssertEqual(format("b\n", broken), .failure(.output("Syntax error")))
		XCTAssertEqual(format("b\n", broken, onSave: true), .success(nil))
	}

	func testCSFixer() throws {
		let binary = try script("php-cs-fixer", #"""
		if [ "$1" = list-files ]; then printf "'./src/A.php'\n"; exit 0; fi
		for last; do :; done
		echo fixed >> "$last"
		"""#)
		let plan = PHPFormatter.Plan(tool: .csFixer, binary: binary, configuration: ".php-cs-fixer.php")
		XCTAssertEqual(format("a\n", plan), .success("a\nfixed\n"))
		XCTAssertEqual(format("a\n", plan, onSave: true), .success("a\nfixed\n"))
		XCTAssertEqual(format("a\n", plan, file: "src/B.php", onSave: true), .success(nil))
		let invalid = try script("invalid", "echo 'Files that were not fixed due to errors reported during linting' >&2")
		XCTAssertEqual(format("a\n", .init(tool: .csFixer, binary: invalid, configuration: nil)), .failure(.unprocessed))
		XCTAssertTrue(PHPFormatter.isListed("a b's.php", in: #"'./a b'\''s.php'"#))
	}

	func testContainerPaths() throws {
		// Writes into the copy it finds by the path in the container.
		let docker = try script("docker", #"""
		for last; do :; done
		echo "$*" > args
		echo fixed >> ".${last#/app}"
		"""#)
		let service = Compose.Service(name: "php", mounts: [.init(source: root.path, target: "/app")])
		let container = try XCTUnwrap(PHPContainer(docker: docker, service: service, root: root))
		let plan = PHPFormatter.Plan(tool: .csFixer, binary: "php-cs-fixer", configuration: ".php-cs-fixer.php")
		let result = PHPFormatter.format("a\n", file: root.appendingPathComponent("A.php"), plan: plan, root: root,
		                                 environment: environment, onSave: false, container: container, timeout: 30)
		XCTAssertEqual(result, .success("a\nfixed\n"))
		let arguments = try String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8)
		XCTAssertTrue(arguments.contains("--config /app/.php-cs-fixer.php"), arguments)
		XCTAssertFalse(arguments.contains(root.path), arguments)
	}

	func testEdits() {
		for (old, new) in [("a\nb\nc\n", "a\nB\nB2\nc\n"), ("a\nb", "x\na\n"), ("", "a\n"), ("a\n", ""), ("č\nb\n", "č\nž\n")] {
			var rope = Rope(old)
			for (range, text) in PHPFormatter.edits(from: old, to: new).reversed() {
				rope.replace(range, with: text)
			}
			XCTAssertEqual(rope.string, new)
		}
		XCTAssertEqual(PHPFormatter.edits(from: "a\nb\nc\n", to: "a\nx\nc\n").map(\.0), [2..<4])
	}

	/// `TEST_RUNNER_MINORIDE_FORMATTERS` names a folder with the Composer installations
	/// `fixer` (friendsofphp/php-cs-fixer) and `dress` (dresscode/dresscode).
	func testRealTools() throws {
		guard let folder = ProcessInfo.processInfo.environment["MINORIDE_FORMATTERS"] else { throw XCTSkip("no formatters") }
		let code = "<?php\nclass A{\n  function f( $a ){ return array($a); }\n}\n"
		for (tool, path) in [(PHPFormatter.Tool.csFixer, "fixer/vendor/bin/php-cs-fixer"), (.dressCode, "dress/vendor/bin/dresscode")] {
			let plan = PHPFormatter.Plan(tool: tool, binary: folder + "/" + path, configuration: nil)
			let formatted = try XCTUnwrap(try format(code, plan, file: "src/A.php").get())
			XCTAssertTrue(formatted.contains("public function f($a)\n    {"), formatted)
			XCTAssertThrowsError(try format("<?php\nclass {{{\n", plan).get())
		}
		try write(".php-cs-fixer.dist.php", #"""
		<?php return (new PhpCsFixer\Config())->setRules(['array_syntax' => ['syntax' => 'short']])
			->setFinder(PhpCsFixer\Finder::create()->in(__DIR__ . '/src'));
		"""#)
		try FileManager.default.createDirectory(at: root.appendingPathComponent("src"), withIntermediateDirectories: true)
		try write("src/A.php", code)
		try write("B.php", code)
		let fixer = PHPFormatter.Plan(tool: .csFixer, binary: folder + "/fixer/vendor/bin/php-cs-fixer",
		                              configuration: ".php-cs-fixer.dist.php")
		XCTAssertTrue(try XCTUnwrap(try format(code, fixer, file: "src/A.php", onSave: true).get()).contains("[$a]"))
		XCTAssertNil(try format(code, fixer, file: "B.php", onSave: true).get())
		try write("dresscode.neon", "use: nette\nexcludePaths: [src]\n")
		let dress = PHPFormatter.Plan(tool: .dressCode, binary: folder + "/dress/vendor/bin/dresscode", configuration: "dresscode.neon")
		XCTAssertEqual(try format(code, dress, file: "src/A.php", onSave: true).get(), code)
		XCTAssertTrue(try XCTUnwrap(try format(code, dress, file: "src/A.php").get()).contains("[$a]"))
	}

	private func format(_ text: String, _ plan: PHPFormatter.Plan, file: String = "src/A.php",
	                    onSave: Bool = false) -> Result<String?, PHPFormatter.Failure> {
		PHPFormatter.format(text, file: root.appendingPathComponent(file), plan: plan, root: root,
		                    environment: environment, onSave: onSave, timeout: 30)
	}

	private func write(_ path: String, _ text: String) throws {
		try Data(text.utf8).write(to: root.appendingPathComponent(path))
	}

	private func script(_ name: String, _ body: String) throws -> String {
		let url = root.appendingPathComponent("vendor/bin/" + name)
		try write("vendor/bin/" + name, "#!/bin/sh\n" + body + "\n")
		try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
		return url.path
	}
}
