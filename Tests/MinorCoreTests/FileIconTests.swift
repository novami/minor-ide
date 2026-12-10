import AppKit
import XCTest
@testable import MinorIDE

@MainActor
final class FileIconTests: XCTestCase {
	/// A misspelled symbol name would show nothing.
	func testEverySymbolExists() {
		let names = ["a.php", "a.phpt", "a.latte", "a.neon", "a.go", "go.mod", "a.js", "a.ts", "a.json", "a.css", "a.scss",
		             "a.html", "a.xml", "a.md", "a.sql", "a.sh", "a.txt", "a.png", "composer.lock", ".env", ".gitignore",
		             "Dockerfile", "Makefile", "a.unknown"]
		for look in names.map({ FileIcon.look(of: $0) }) + [FileIcon.look(of: "src", isDirectory: true)] {
			XCTAssertNotNil(NSImage(systemSymbolName: look.symbol, accessibilityDescription: nil), look.symbol)
		}
	}

	func testKindByName() {
		XCTAssertEqual(FileIcon.look(of: "app/Model/User.PHP"), FileIcon.look(of: "index.php"))
		XCTAssertEqual(FileIcon.look(of: ".env.local").symbol, "key")
		XCTAssertEqual(FileIcon.look(of: "docker/Dockerfile").symbol, "shippingbox")
		XCTAssertEqual(FileIcon.look(of: "views.php", isDirectory: true).symbol, "folder.fill")
	}
}
