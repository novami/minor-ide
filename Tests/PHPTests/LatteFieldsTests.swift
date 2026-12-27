import XCTest
@testable import MinorIDE

final class LatteFieldsTests: XCTestCase {
	private let base = [
		"vendor/nette/forms/Form.php": "<?php namespace Nette\\Forms; class Container { function addText($name): Controls\\TextInput {} function addContainer($name): self {} function setDefaults($values): static {} function getValues($type = null) {} } class Form extends Container {}",
		"vendor/nette/application/Form.php": "<?php namespace Nette\\Application\\UI; class Form extends \\Nette\\Forms\\Form {} class Presenter {}",
		"app/FormFactory.php": """
		<?php namespace App; use Nette\\Application\\UI\\Form; class FormFactory {
			function create(): Form { $form = new Form; $form->addText('email'); $form->onValidate[] = function (Form $form, \\stdClass $values) { strlen($values->email); }; return $form; }
		}
		""",
		"app/UserData.php": "<?php namespace App; class UserData { public string $email; public string $name; }",
		"app/presenters/SignPresenter.php": """
		<?php namespace App; use Nette\\Application\\UI\\Form; class SignPresenter extends \\Nette\\Application\\UI\\Presenter {
			private FormFactory $forms;
			function createComponentSignForm(): Form {
				$form = $this->forms->create();
				$form->addText('name')->addConditionOn($form['email'], 1);
				$address = $form->addContainer('address'); $address->addText('street');
				$form->setDefaults(['email' => 'x', 'address' => ['street' => 'y']]);
				$form->onSuccess[] = [$this, 'signFormSucceeded'];
				return $form;
			}
			function signFormSucceeded(Form $form, \\stdClass $values): void {
				$this->log($values); $this->db->insert($values); echo "$values->email {$values->address->street}"; $mail->email = 1;
				$form['email']->addError('email');
			}
			private function log($data) { ['email' => $email] = $data; }
			function actionIn() { $this['signForm']['email']->setValue(1); $this['signForm']->setDefaults($this->row()); $this['editForm']['email']; }
			function createComponentEditForm(): Form { $form = new Form; $form->addText('email'); $form->onSuccess[] = $this->saved(...); return $form; }
			function saved(Form $form) { $values = $form->getValues('array'); $values['email']; }
		}
		""",
		"app/presenters/UserPresenter.php": """
		<?php namespace App; use Nette\\Application\\UI\\Form; class UserPresenter extends \\Nette\\Application\\UI\\Presenter {
			function createComponentUserForm(): Form { $form = new Form; $form->addText('email'); $form->onSuccess[] = [$this, 'userSaved']; $data['email'] = 1; $form->setDefaults($data); return $form; }
			function userSaved(Form $form, UserData $data) { $this->mail($data->email); }
			function createComponentOtherForm(): Form { $form = new Form; $form->addText('email'); $form->onSuccess[] = function (UserData $user) { $user->email; }; return $form; }
		}
		""",
		"app/templates/Sign/in.latte": "{form signForm}{label email /}{input email}{inputError 'email'}{$form['email']->error}{formContainer address}{input street}{/formContainer}{include 'part.latte'}{/form}{form editForm}{input email}{/form}",
		"app/templates/Sign/part.latte": "<input n:name=\"email\">",
		"app/templates/User/user.latte": "<form n:name=\"userForm\"><input n:name=email></form>{control otherForm}<script>$('#frm-userForm-email, [name=\"email\"]')</script>",
	]

	private func fields(_ text: String, in path: String, _ offset: Int, _ files: [String: String]) throws -> LatteFields? {
		let sources = files.mapValues { Array($0.utf8) }, index = PHPIndex(), source = try XCTUnwrap(sources[path])
		for (path, source) in sources where path.hasSuffix(".php") { index.update(path, source: source) }
		let place = try XCTUnwrap(source.firstRange(of: Array(text.utf8)), text), own = Set(files.keys.filter { !$0.hasPrefix("vendor") })
		return LatteFields(at: place.lowerBound + offset, source: source, path: path, owners: LatteOwners(navigation: LatteNavigation(files: own, index: index) { sources[$0] }))
	}

	/// How many places change in each file, what is around them, and what is only shown.
	private func found(_ text: String, in path: String, _ offset: Int = 1) throws -> [String: [String]] {
		guard let rename = try fields(text, in: path, offset, base)?.rename() else { return [:] }
		var result: [String: [String]] = [:]
		func around(_ path: String, _ range: Range<Int32>) -> String {
			let source = Array((base[path] ?? "").utf8).map { $0 == 10 || $0 == 9 ? 32 : $0 }
			return String(decoding: source[max(0, Int(range.lowerBound) - 8)..<Int(range.upperBound)], as: UTF8.self)
		}
		for (path, ranges) in rename.places { result[LatteNavigation.name(path)] = ranges.sorted { $0.lowerBound < $1.lowerBound }.map { around(path, $0) } }
		for place in rename.possible { result["?" + LatteNavigation.name(place.path), default: []].append("\(place.reason) " + around(place.path, place.range)) }
		return result
	}

	func testFromEveryPlace() throws {
		let expected = try found("email /}", in: "app/templates/Sign/in.latte")
		XCTAssertEqual(expected, [
			"FormFactory.php": ["ddText('email", "values->email"],
			"SignPresenter.php": ["($form['email", "aults(['email", "values->email", " $form['email", "ta) { ['email", "Form']['email"],
			"in.latte": ["}{label email", "}{input email", "tError 'email", "{$form['email"],
			"part.latte": ["n:name=\"email"],
			"?SignPresenter.php": ["values >insert($values", "values Form']->setDefaults"],
			"?user.latte": ["text  [name=\"email"],
		])
		for (text, path, offset) in [("'email'", "app/FormFactory.php", 1), ("->email", "app/FormFactory.php", 3), ("['email'] = $data", "app/presenters/SignPresenter.php", 3), ("\"email\"", "app/templates/Sign/part.latte", 2)] where base[path]?.contains(text) == true {
			XCTAssertEqual(try found(text, in: path, offset), expected, text)
		}
	}

	func testFormsOfOnePresenterStayApart() throws {
		XCTAssertEqual(try found("'email'); $form->onSuccess[] = $this", in: "app/presenters/SignPresenter.php"), [
			"SignPresenter.php": ["Form']['email", "ddText('email", "values['email"], "in.latte": ["}{input email"], "?user.latte": ["text  [name=\"email"],
		])
	}

	func testContainer() throws {
		let expected = try found("street}", in: "app/templates/Sign/in.latte")
		XCTAssertEqual(expected["SignPresenter.php"]?.count, 3)
		XCTAssertEqual(expected["in.latte"], ["}{input street"])
		XCTAssertEqual(try found("address}{input", in: "app/templates/Sign/in.latte")["SignPresenter.php"]?.count, 3)
	}

	/// Nette fills the property by the name of the field, so all forms of the class go with it.
	func testPropertyOfValues() throws {
		let expected = try found("=email>", in: "app/templates/User/user.latte")
		XCTAssertEqual(expected["UserData.php"]?.count, 1)
		XCTAssertEqual(expected["UserPresenter.php"]?.count, 4)
		XCTAssertEqual(expected["?user.latte"], ["form serForm-email", "text  [name=\"email"])
		XCTAssertEqual(expected["?UserPresenter.php"], ["elsewhere  $data['email", "values efaults($data"])
		XCTAssertEqual(try found("$email", in: "app/UserData.php"), expected)
		XCTAssertEqual(try found("->email)", in: "app/presenters/UserPresenter.php", 3), expected)
	}

	/// The name is only in the template and the class, the code puts it together.
	func testNameMadeAtRunTime() throws {
		var files = base
		files["app/presenters/UserPresenter.php"] = """
		<?php namespace App; use Nette\\Application\\UI\\Form; class UserPresenter extends \\Nette\\Application\\UI\\Presenter {
			function createComponentUserForm(): Form { $form = new Form; foreach (['ma'] as $x) { $form->addText('e' . $x); } $form->onSuccess[] = function (Form $form, UserData $data) { $data->email; }; return $form; }
		}
		"""
		for (text, path) in [("=email>", "app/templates/User/user.latte"), ("$email", "app/UserData.php")] {
			let rename = try XCTUnwrap(fields(text, in: path, 1, files)?.rename())
			XCTAssertEqual(rename.places.mapValues(\.count), ["app/UserData.php": 1, "app/presenters/UserPresenter.php": 1, "app/templates/User/user.latte": 1])
			XCTAssertEqual(rename.possible.filter { $0.path.hasSuffix("UserPresenter.php") }.map(\.reason), [.runTime])
		}
	}

	/// The form goes through a method of the factory that has the name of one of the presenter.
	func testFactoryWithMethodsOfItsOwn() throws {
		var files = base
		files["app/Extra.php"] = "<?php namespace App; class Extra { function extend(\\Nette\\Application\\UI\\Form $form) { $form->addText('phone'); } }"
		files["app/FormFactory.php"] = """
		<?php namespace App; use Nette\\Application\\UI\\Form; class FormFactory {
			private Extra $extra;
			function create(): Form { $form = new Form; $this->log($form); $form->onSuccess[] = [$this, 'saved']; return $form; }
			function log(Form $form) { $this->extra->extend($form); }
			function saved(Form $form, \\stdClass $values) { $values->phone; }
		}
		"""
		files["app/templates/Sign/in.latte"] = "{form signForm}{input phone}{/form}"
		let rename = try XCTUnwrap(fields("phone", in: "app/templates/Sign/in.latte", 1, files)?.rename())
		XCTAssertEqual(rename.places.mapValues(\.count), ["app/Extra.php": 1, "app/FormFactory.php": 1, "app/templates/Sign/in.latte": 1])
		XCTAssertEqual(rename.hidden, 0)
	}

	func testNewNames() throws {
		let rename = try XCTUnwrap(fields("email /}", in: "app/templates/Sign/in.latte", 0, base)?.rename())
		XCTAssertEqual(try rename.plan(to: "mail").edits.count, 4)
		for (name, refusal) in [("name", PHPRename.Refusal.taken), ("e-mail", .invalidName), ("poštа", .invalidName)] {
			XCTAssertThrowsError(try rename.plan(to: name)) { XCTAssertEqual($0 as? PHPRename.Refusal, refusal) }
		}
		XCTAssertNil(try fields("$mail->email", in: "app/presenters/SignPresenter.php", 8, base)?.rename())
	}
}

final class NameSearchTests: XCTestCase {
	func testContains() {
		func contains(_ text: String, _ needle: String) -> Bool { PHPUsages.contains(Array(text.utf8), Array(needle.utf8)) }
		for (text, needle) in [("abc", "abc"), ("xxABC", "abc"), ("tEsT", "TeSt"), ("aaab", "aab"), ("a['x']", "['X"), ("Příliš", "liš"), ("e", "E"), ("getget_", "get_")] { XCTAssertTrue(contains(text, needle), needle) }
		for (text, needle) in [("", "a"), ("ab", "abc"), ("abab", "abb"), ("a", ""), ("@bc", "`bc"), ("a[", "a{"), ("xab", "abx")] { XCTAssertFalse(contains(text, needle), needle) }
	}
}
