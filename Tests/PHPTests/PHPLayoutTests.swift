import XCTest
@testable import MinorIDE

final class PHPLayoutTests: XCTestCase {
	private func check(_ source: String, _ expected: String, unit: String = "    ", line: UInt = #line) {
		let result = PHPLayout.format("<?php\n\n" + source, unit: unit)
		XCTAssertEqual(try? result.get(), "<?php\n\n" + expected + "\n", "\(result)", line: line)
		// Formatting again changes nothing.
		XCTAssertEqual(try? PHPLayout.format("<?php\n\n" + expected + "\n", unit: unit).get(), "<?php\n\n" + expected + "\n", line: line)
	}

	func testHeaderAndClass() {
		let source = "<?php declare(strict_types = 1);\nnamespace App;\nuse A\\B;\nuse C\\{D,E};\nfinal class  Page extends Base implements One,Two{\n\n\tuse T;\n\tconst A=1;\n\tpublic function __construct(private ?Foo $foo,int|string $id=NULL){ parent::__construct( $id ); }\n\tabstract function none() : ?INT;\n\n}\n\n\n"
		XCTAssertEqual(try PHPLayout.format(source, unit: "    ").get(), """
		<?php

		declare(strict_types=1);

		namespace App;

		use A\\B;
		use C\\{D, E};

		final class Page extends Base implements One, Two
		{
		    use T;
		    const A = 1;
		    public function __construct(private ?Foo $foo, int|string $id = null)
		    {
		        parent::__construct($id);
		    }
		    abstract function none(): ?int;
		}

		""")
	}

	func testControlStructures() {
		check("if($a){\nb();}\nelse if ( $b ) { c(); d(); } ELSE\n{\n\n  e();\n\n}\ntry{ f(); }\ncatch(A|B $e){} finally { g(); }\ndo { h(); } while($x);\nfor($i=0;$i<3;$i++) { continue; }\nforeach($a as $k=>$v) echo $v;\nfor (;;) {\n}", """
		if ($a) {
		    b();
		} else if ($b) {
		    c();
		    d();
		} else {
		    e();
		}
		try {
		    f();
		} catch (A|B $e) {
		} finally {
		    g();
		}
		do {
		    h();
		} while ($x);
		for ($i = 0; $i < 3; $i++) {
		    continue;
		}
		foreach ($a as $k => $v) echo $v;
		for (;;) {
		}
		""")
		check("switch($a){\ncase 1:\n// one\nb();\nbreak;\n// two\ncase 2: return 3;\ndefault:\nc();\n}\nif ($a)\nb();\nelse\nc();\nif ($a):\nb();\nelse:\nc();\nendif;", """
		switch ($a) {
		    case 1:
		        // one
		        b();
		        break;
		    // two
		    case 2: return 3;
		    default:
		        c();
		}
		if ($a)
		    b();
		else
		    c();
		if ($a):
		    b();
		else:
		    c();
		endif;
		""")
	}

	func testExpressionsKeepTheirLines() {
		check("""
		$a=$b.'x'.-$c+  +$d;
		$long    = 1;
		$x = $a?:$b;
		$y = $a ?$b:$c;
		$q = $this -> db
		  ->where( [
		'a'=>1,
		    'b' => fn($x)=>$x*2,
		  ] )
		      ->run(function($x)use(&$y):int{ return $x; });
		if (
		$a
		&& foo($b ,
		$c)
		) {
		}
		return match($a){
		1,2=>'x',
		default => [
		1 ],
		};
		""", """
		$a = $b . 'x' . -$c +  +$d;
		$long    = 1;
		$x = $a ?: $b;
		$y = $a ? $b : $c;
		$q = $this->db
		    ->where([
		        'a' => 1,
		        'b' => fn($x) => $x * 2,
		    ])
		    ->run(function ($x) use (&$y): int { return $x; });
		if (
		    $a
		    && foo($b,
		        $c)
		) {
		}
		return match ($a) {
		    1, 2 => 'x',
		    default => [
		        1 ],
		};
		""")
	}

	func testSignaturesAttributesAndComments() {
		check("""
		/**
		* Doc
		   */
		#[Route('/')]
		abstract class A {
		  /**
		   * Two
		   */
		  #[Get]
		  public function a(
		    #[Id] int $a,   // first
		      string ...$b
		  )
		  { // why
		    /* one */ $x = 1; /* two */
		    // last
		  }
		  public string $n { get => $this->x; set(string $v) { $this->x = $v; } }
		  function  empty() {}
		}
		$o = new class($a) extends B
		{
		  public $x;
		};
		""", """
		/**
		 * Doc
		 */
		#[Route('/')]
		abstract class A
		{
			/**
			 * Two
			 */
			#[Get]
			public function a(
				#[Id] int $a,   // first
				string ...$b
			) { // why
				/* one */ $x = 1; /* two */
				// last
			}
			public string $n { get => $this->x; set(string $v) { $this->x = $v; } }
			function empty()
			{
			}
		}
		$o = new class($a) extends B {
			public $x;
		};
		""", unit: "\t")
	}

	func testStringsAndNamesStay() {
		check("""
		$a = "x  {$b [ 'c' ]}  ${d}
		  y";
		$c = <<<X
		    {$a}
		  text
		  X;
		foo(TRUE, True::NULL, $x->LIST(), false: NULL);
		class B { const NULL = 1; function NEW() { return Self::NEW; } }
		""", """
		$a = "x  {$b [ 'c' ]}  ${d}
		  y";
		$c = <<<X
		    {$a}
		  text
		  X;
		foo(true, True::NULL, $x->LIST(), false: null);
		class B
		{
		    const NULL = 1;
		    function NEW()
		    {
		        return Self::NEW;
		    }
		}
		""")
	}

	func testShortClosureWithABodyInsideIsWrapped() {
		check("$f = function () { if ($a) b(); if ($c) { d(); } };", """
		$f = function () {
		    if ($a) b();
		    if ($c) {
		        d();
		    }
		};
		""")
	}

	func testRefusals() {
		XCTAssertEqual(PHPLayout.format("<?php foo(;", unit: "\t"), .failure(.syntaxError))
		XCTAssertEqual(PHPLayout.format("<p><?php echo 1 ?></p>", unit: "\t"), .failure(.template))
		XCTAssertEqual(try PHPLayout.format("", unit: "\t").get(), "")
		XCTAssertEqual(try PHPLayout.format("#!/usr/bin/php\n<?php\nfoo( );", unit: "\t").get(), "#!/usr/bin/php\n<?php\n\nfoo();\n")
	}

	/// Formats every PHP file of a folder: `TEST_RUNNER_MINORIDE_PHP_CORPUS=<folder>`, the results go to
	/// `TEST_RUNNER_MINORIDE_PHP_OUTPUT=<folder>` when set.
	func testCorpus() throws {
		guard let folder = ProcessInfo.processInfo.environment["MINORIDE_PHP_CORPUS"] else { throw XCTSkip("no corpus") }
		var counts: [String: Int] = [:]
		for case let file as URL in FileManager.default.enumerator(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil)! where file.pathExtension == "php" {
			guard let source = try? String(contentsOf: file, encoding: .utf8) else { continue }
			switch PHPLayout.format(source.replacingOccurrences(of: "\r\n", with: "\n"), unit: source.contains("\n\t") ? "\t" : "    ") {
			case .success(let once):
				counts["formatted", default: 0] += 1
				if once == source { counts["unchanged", default: 0] += 1 }
				if let output = ProcessInfo.processInfo.environment["MINORIDE_PHP_OUTPUT"] {
					let copy = URL(fileURLWithPath: output + file.path.replacingOccurrences(of: folder, with: ""))
					try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
					try once.write(to: copy, atomically: true, encoding: .utf8)
				}
				let twice = try? PHPLayout.format(once, unit: source.contains("\n\t") ? "\t" : "    ").get()
				if twice != once { XCTFail("not stable: " + file.path) }
			case .failure(.changedCode): XCTFail("changed: " + file.path)
			case .failure(let failure): counts["\(failure)", default: 0] += 1
			}
		}
		XCTContext.runActivity(named: "corpus \(counts)") { _ in }
	}
}
