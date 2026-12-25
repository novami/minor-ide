import Foundation

/// A line of a test file that starts a test, or a class of tests.
nonisolated public struct TestPoint: Equatable, Sendable {
	/// 0-based.
	public var line: Int
	/// Of the function, method or class.
	public let name: String
	/// A class stands for all tests of its file.
	public let isClass: Bool
	/// Of JavaScript: a regular expression for the full names of what it runs.
	public var pattern: String?

	/// What runs it.
	public func request(in file: URL) -> ProjectRun.Request {
		if let pattern { return .test(file, name: pattern) }
		return isClass ? .testFile(file) : .test(file, name: name)
	}

	/// The tests of a Go or PHP file by its text. A subtest or a data set is no point of its own.
	public static func points(in source: [UInt8], file: String) -> [TestPoint] {
		if file.hasSuffix("_test.go") {
			return GoTestLocator.tests(in: String(decoding: source, as: UTF8.self))
				.map { TestPoint(line: $0.line, name: $0.name, isClass: false) }
		}
		if JSTests.isTestFile(file) { return JSTests.points(in: source) }
		return file.hasSuffix(".go") ? [] : php(PHPParser.parse(source))
	}

	/// Classes that end with "Test" or extend a "…TestCase", with their public test methods.
	private static func php(_ tree: PHPSyntaxTree) -> [TestPoint] {
		var found: [TestPoint] = []
		var line = 0, position = 0
		/// Asked for in the order of the text.
		func lineNumber(of token: Int) -> Int {
			let start = Int(tree.tokens[token].start)
			while position < start {
				if tree.source[position] == 0x0A { line += 1 }
				position += 1
			}
			return line
		}
		var stack = [0]
		while let node = stack.popLast() {
			let children = tree.children(of: node)
			guard tree.nodes[node].kind == .classDeclaration else {
				if [.file, .namespace, .block, .ifStatement].contains(tree.nodes[node].kind) { stack += children.reversed() }
				continue
			}
			guard let name = tree.child(node, .name), !tree.nodes[node].modifiers.contains(.abstract) else { continue }
			let parent = tree.child(node, .extendsClause).flatMap { tree.child($0, .name) }.map(tree.text(of:)) ?? ""
			guard tree.text(of: name).hasSuffix("Test") || parent.hasSuffix("TestCase") else { continue }
			let methods = tree.child(node, .classBody).map { tree.children(of: $0, .method) } ?? []
			var points: [TestPoint] = []
			let classLine = lineNumber(of: Int(tree.nodes[name].firstToken))
			for method in methods {
				guard let name = tree.child(method, .name), isTest(method, name: tree.text(of: name), in: tree) else { continue }
				points.append(TestPoint(line: lineNumber(of: Int(tree.nodes[name].firstToken)), name: tree.text(of: name), isClass: false))
			}
			if !points.isEmpty { found.append(TestPoint(line: classLine, name: tree.text(of: name), isClass: true)) }
			found += points
		}
		return found
	}

	private static func isTest(_ method: Int, name: String, in tree: PHPSyntaxTree) -> Bool {
		guard tree.nodes[method].modifiers.isDisjoint(with: [.private, .protected, .abstract, .static]) else { return false }
		if name.lowercased().hasPrefix("test") { return true }
		let attributes = tree.children(of: method, .attributeGroup).flatMap { tree.children(of: $0, .attribute) }
		if attributes.contains(where: { tree.child($0, .name).map(tree.text(of:))?.split(separator: "\\").last == "Test" }) { return true }
		guard let comment = tree.docComment(before: Int(tree.nodes[method].firstToken)) else { return false }
		return tree.text(of: tree.tokens[comment]).contains(#/@test\b/#)
	}

	/// The files that test `file`, or those it tests, by the usual names: `User.php` has `UserTest.php`,
	/// `User.phpt` or `User.name.phpt`, `user.go` has `user_test.go`,
	/// `User.vue` has `User.test.ts`. The paths are relative.
	public static func counterparts(of file: String, among files: [String]) -> [String] {
		guard let own = Pair(file) else { return [] }
		let found = files.filter { path in
			guard path != file, let other = Pair(path), other.isTest != own.isTest, other.language == own.language, other.name == own.name else { return false }
			// A Go test lies beside the code.
			return own.language != .go || (path as NSString).deletingLastPathComponent == (file as NSString).deletingLastPathComponent
		}
		// The closest first: the most folders in common, wherever they are in the path.
		let folders = Set(file.split(separator: "/").dropLast().map { $0.lowercased() })
		func distance(_ path: String) -> Int { -path.split(separator: "/").dropLast().count { folders.contains($0.lowercased()) } }
		return found.sorted { (distance($0), $0) < (distance($1), $1) }
	}

	private struct Pair {
		/// Of the tested code.
		let name: String
		let isTest: Bool
		let language: Language

		enum Language { case go, php, script }

		init?(_ path: String) {
			let file = (path as NSString).lastPathComponent
			if file.hasSuffix(".go") {
				(language, isTest) = (.go, file.hasSuffix("_test.go"))
				name = String(file.dropLast(isTest ? 8 : 3))
			} else if file.hasSuffix(".phpt") {
				(language, isTest) = (.php, true)
				let first = String(file.split(separator: ".")[0])
				name = first.hasSuffix("Test") && first != "Test" ? String(first.dropLast(4)) : first
			} else if file.hasSuffix(".php") {
				language = .php
				isTest = file.hasSuffix("Test.php") && file != "Test.php"
				name = String(file.dropLast(isTest ? 8 : 4))
			} else if let match = file.wholeMatch(of: #/(.+?)(\.(?:test|spec))?\.(?:[cm]?[jt]sx?|vue)/#), !file.hasSuffix(".d.ts") {
				language = .script
				isTest = match.2 != nil
				name = String(match.1)
			} else {
				return nil
			}
		}
	}
}
