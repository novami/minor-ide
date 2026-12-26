import XCTest
@testable import MinorIDE

final class PHPMoveNamespacesTests: XCTestCase {
	private let rules = [PHPAutoload.Rule(prefix: "App", folder: "app"), PHPAutoload.Rule(prefix: "Tests", folder: "tests")]

	private func result(_ files: [String: String], _ path: String, to target: String, renamed: (old: String, new: String)? = nil) -> (files: [String: String], possible: [String], changed: Set<String>) {
		let sources = files.mapValues { Array($0.utf8) }, index = PHPIndex()
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		let plan = PHPMoveNamespaces(path, code: Array(files.keys), rules: rules, index: index) { sources[$0] }.plan(to: target, renamed: renamed)
		var changed: [String: String] = [:]
		for (file, edits) in plan.edits {
			var text = sources[file]!
			for edit in edits.reversed() {
				XCTAssertTrue(edit.range.isEmpty || plan.replaced.contains(String(decoding: text[Int(edit.range.lowerBound)..<Int(edit.range.upperBound)], as: UTF8.self).lowercased()))
				text.replaceSubrange(Int(edit.range.lowerBound)..<Int(edit.range.upperBound), with: Array(edit.text.utf8))
			}
			changed[file] = String(decoding: text, as: UTF8.self)
		}
		return (changed, plan.possible.map { LatteNavigation.name($0.place.path) + " → " + ($0.text ?? "?") }, plan.changed)
	}

	func testFolderWithItsNamespaces() {
		let files = [
			"app/Model/User.php": "<?php\nnamespace App\\Model;\n\nclass User extends Base { public Data\\Row $row; /** @var Base */ public $b; }\n",
			"app/Model/Base.php": "<?php\nnamespace App\\Model;\n\nclass Base { function x(): \\App\\Main { return new \\App\\Main; } }\n",
			"app/Model/Data/Row.php": "<?php\nnamespace App\\Model\\Data;\n\nuse App\\Model\\User;\n\nclass Row { function user(): User {} }\n",
			"app/Main.php": "<?php\nnamespace App;\n\nuse App\\Model\\{User, Data\\Row as R};\nuse App\\Model\\Base;\n\nclass Main { function x(R $r, Model\\User $u) { return [User::class, Base::class, 'App\\Model\\User', \"App\\\\Model\"]; } }\n",
			"config/x.neon": "services:\n\t- App\\Model\\User\nmapping: App\\Model\\*\n",
			"app/a.latte": "{varType App\\Model\\User $user}",
		]
		let found = result(files, "app/Model", to: "app/Core/Entity")
		XCTAssertEqual(found.files, [
			"app/Model/User.php": "<?php\nnamespace App\\Core\\Entity;\n\nclass User extends Base { public \\App\\Core\\Entity\\Data\\Row $row; /** @var Base */ public $b; }\n",
			"app/Model/Base.php": "<?php\nnamespace App\\Core\\Entity;\n\nclass Base { function x(): \\App\\Main { return new \\App\\Main; } }\n",
			"app/Model/Data/Row.php": "<?php\nnamespace App\\Core\\Entity\\Data;\n\nuse App\\Core\\Entity\\User;\n\nclass Row { function user(): User {} }\n",
			"app/Main.php": "<?php\nnamespace App;\n\nuse App\\Core\\Entity\\User;\nuse App\\Core\\Entity\\Data\\Row as R;\nuse App\\Core\\Entity\\Base;\n\nclass Main { function x(R $r, \\App\\Core\\Entity\\User $u) { return [User::class, Base::class, 'App\\Model\\User', \"App\\\\Model\"]; } }\n",
			"config/x.neon": "services:\n\t- App\\Core\\Entity\\User\nmapping: App\\Model\\*\n",
			"app/a.latte": "{varType App\\Core\\Entity\\User $user}",
		])
		XCTAssertEqual(found.possible, ["Main.php → App\\Core\\Entity\\User", "Main.php → App\\\\Core\\\\Entity", "x.neon → App\\Core\\Entity"])
	}

	/// Whole names have the new one in them, `PHPRename` changes the short ones.
	func testFileWithAnotherName() {
		let files = [
			"app/Model/User.php": "<?php\nnamespace App\\Model;\n\nclass User { function a(): User {} }\n",
			"app/Model/Base.php": "<?php\nnamespace App\\Model;\n\nclass Base { public User $a; }\n",
			"app/Model/Role.php": "<?php\nnamespace App\\Model;\n\nuse App\\X\\Person;\n\nclass Role { public User $a; public Person $b; }\n",
			"app/Main.php": "<?php\nnamespace App;\n\nuse App\\Model\\{User as U, Base};\n\nclass Main { const A = Model\\User::class . 'App\\Model\\User'; }\n",
		]
		let found = result(files, "app/Model/User.php", to: "app/Core/Person.php", renamed: ("User", "Person"))
		XCTAssertEqual(found.files, [
			"app/Model/User.php": "<?php\nnamespace App\\Core;\n\nclass User { function a(): User {} }\n",
			"app/Model/Base.php": "<?php\nnamespace App\\Model;\n\nuse App\\Core\\Person;\n\nclass Base { public User $a; }\n",
			"app/Model/Role.php": "<?php\nnamespace App\\Model;\n\nuse App\\X\\Person;\n\nclass Role { public \\App\\Core\\Person $a; public Person $b; }\n",
			"app/Main.php": "<?php\nnamespace App;\n\nuse App\\Model\\{Base};\nuse App\\Core\\Person as U;\n\nclass Main { const A = \\App\\Core\\Person::class . 'App\\Model\\User'; }\n",
		])
		XCTAssertEqual(found.possible, ["Main.php → App\\Core\\Person"])
	}

	/// The neighbors of one file are imported in it, and it is in them.
	func testOneFile() {
		let files = [
			"app/Model/User.php": "<?php\nnamespace App\\Model;\n\nuse App\\X;\n\nclass User extends Base { /** @param Role $r */ function a(Role $r, X $x, Date $d) { return strlen(''); } }\n",
			"app/Model/Base.php": "<?php\nnamespace App\\Model;\n\nclass Base { /** @var User[] */ public $users; }\n",
			"app/Model/Role.php": "<?php\nnamespace App\\Model;\n\nuse App\\Other\\User;\n\nenum Role { const A = User::class . namespace\\User::class; }\n",
			"app/Other/Date.php": "<?php\nnamespace App\\Other;\n\nclass Date { public \\App\\Model\\User $u; }\n",
			"tests/UserTest.php": "<?php\nnamespace Tests;\n\nuse App\\Model\\{\n\tBase,\n\tUser,\n};\n\nclass UserTest {}\n",
		]
		XCTAssertEqual(result(files, "app/Model/User.php", to: "app/Other/User.php").files, [
			"app/Model/User.php": "<?php\nnamespace App\\Other;\n\nuse App\\X;\nuse App\\Model\\Base;\nuse App\\Model\\Role;\nuse App\\Model\\Date;\n\nclass User extends Base { /** @param Role $r */ function a(Role $r, X $x, Date $d) { return strlen(''); } }\n",
			"app/Model/Base.php": "<?php\nnamespace App\\Model;\n\nuse App\\Other\\User;\n\nclass Base { /** @var User[] */ public $users; }\n",
			"app/Model/Role.php": "<?php\nnamespace App\\Model;\n\nuse App\\Other\\User;\n\nenum Role { const A = User::class . \\App\\Other\\User::class; }\n",
			"app/Other/Date.php": "<?php\nnamespace App\\Other;\n\nclass Date { public \\App\\Other\\User $u; }\n",
			"tests/UserTest.php": "<?php\nnamespace Tests;\n\nuse App\\Model\\{\n\tBase,\n};\nuse App\\Other\\User;\n\nclass UserTest {}\n",
		])
	}

	func testWhatKeepsItsNamespace() {
		let user = ["app/Model/User.php": "<?php namespace App\\Model; class User {}", "app/Data/User.php": "<?php namespace App\\Data; class User {}"]
		// The rule of Composer goes with its folder, a new name of the file is not one of the class, and names must be possible and free.
		for (path, target) in [("app", "src"), ("app/Model/User.php", "app/Model/Person.php"), ("app/Model", "app/my-model"), ("app/Model", "lib/Model"), ("app/Model/User.php", "app/Data/User.php"), ("app/Model", "app/Class")] {
			XCTAssertEqual(result(user, path, to: target).changed, [], target)
		}
		XCTAssertEqual(result(["app/Model/f.php": "<?php namespace App\\Model; function f() {} class f {}", "app/Model/g.php": "<?php namespace Else; class g {}"], "app/Model", to: "app/X").changed, [])
		XCTAssertEqual(result(user, "app/Model", to: "tests/Model").files["app/Model/User.php"], "<?php namespace Tests\\Model; class User {}")
	}
}
