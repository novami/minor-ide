import XCTest
@testable import MinorIDE

final class NetteServicesTests: XCTestCase {
	private let container = #"""
	<?php
	class Container_abc extends Nette\DI\Container {
		protected array $aliases = ['mailer' => 'mail.mailer'];
		protected array $wiring = [
			'Nette\DI\Container' => [['container']],
			'Nette\Mail\Mailer' => [['mail.mailer']],
			'App\Users' => [['01']],
			'App\Store' => [['01', '02', 'extra.store']],
			'App\Orders' => [['02']],
			'App\Hidden' => [2 => ['03']],
		];
		public function createService01(): App\Users { return new App\Users($this->getService('mail.mailer'), 'x'); }
		public function createService02(): App\Orders { $service = new App\Orders(new App\Clock); return $service; }
		public function createService03(): App\Hidden { return new App\Hidden; }
		public function createServiceMail__mailer(): Nette\Mail\Mailer { return new Nette\Mail\SmtpMailer; }
	}
	"""#

	private let neon = #"""
	parameters:
		services: 1
	services:
		# comment
		mail.mailer: App\MailerFactory::create(%host%)
		- App\Users(limit: 5)
		-
			create: App\Late(..., 1)
			setup:
				- setFoo(App\Wrong)
		- {create: App\Inline, autowired: false}
		other:
			type: App\Contract
			create: App\Unknown::make
			arguments: [1]
		- create: App\Bullet
		  tags: [a]
		alias: @mail.mailer
	search:
		- in: x
	"""#

	private func index(_ extra: String = "") -> PHPIndex {
		let index = PHPIndex()
		index.update("lib.php", source: Array(#"""
		<?php
		namespace Nette\Mail { interface Mailer {} class SmtpMailer implements Mailer {} }
		namespace App {
			class MailerFactory { public static function create(): \Nette\Mail\Mailer {} }
			interface Store {} class Orders implements Store {} class Hidden {} class Clock {} class Nowhere {}
			interface Contract {} class Late {} class Fresh extends Late {} class Inline {} class Bullet {}
		}
		"""#.utf8))
		index.update("new.php", source: Array("<?php namespace App; class Written {}".utf8))
		return index
	}

	func testDefinitions() {
		let found = NetteServices.definitions(in: Array(neon.utf8))
		XCTAssertEqual(found.map(\.name), ["mail.mailer", "", "", "", "other", ""])
		XCTAssertEqual(found.map(\.type), ["App\\MailerFactory", "App\\Users", "App\\Late", "App\\Inline", "App\\Contract", "App\\Bullet"])
		XCTAssertEqual(found[0].creator, "create")
		XCTAssertEqual(found[1].given, .init(names: ["limit"]))
		XCTAssertEqual(found[2].given, .init(positions: [1]))
		XCTAssertTrue(found[4].given.isUnclear)
		XCTAssertEqual(NetteServices.definitions(in: Array("services:\n- App\\A\n- App\\B\nx: 1".utf8)).map(\.type), ["App\\A", "App\\B"])
		XCTAssertEqual(NetteServices.definitions(in: Array("a: 1".utf8)), [])
	}

	private func services(configDate: Date = Date(timeIntervalSince1970: 50)) -> NetteServices {
		NetteServices(container: (Array(container.utf8), Date(timeIntervalSince1970: 100)),
		              configs: [("config/services.neon", Array(neon.utf8), configDate)], index: index())
	}

	func testServices() {
		let services = services()
		XCTAssertEqual(services.service(named: "mail.mailer")?.type, "Nette\\Mail\\Mailer")
		XCTAssertEqual(services.service(named: "mail.mailer")?.place?.path, "config/services.neon")
		XCTAssertNotNil(services.service(named: "01")?.place)
		XCTAssertNil(services.service(named: "02")?.place)
		XCTAssertEqual(services.service(named: "02")?.given.positions, [0])
		XCTAssertEqual(services.services.count, 8)
		// Without a compiled container the configuration is all there is.
		let written = NetteServices(container: nil, configs: [("a.neon", Array(neon.utf8), nil)], index: index())
		XCTAssertEqual(written.services.first?.type, "Nette\\Mail\\Mailer")
	}

	private func problems(_ code: String, configDate: Date = Date(timeIntervalSince1970: 50)) -> [String] {
		services(configDate: configDate).problems(in: PHPParser.parse(Array(("<?php namespace App; use Nette\\Mail\\Mailer; " + code).utf8)), path: "a.php", index: index()) {
			Date(timeIntervalSince1970: $0 == "new.php" ? 200 : 10)
		}.map { "\($0.kind) \($0.name) \($0.detail)".trimmingCharacters(in: .whitespaces) }
	}

	func testAutowiring() {
		XCTAssertEqual(problems("class Users { function __construct(Mailer $m, string $x, Nowhere $n, ?Nowhere $o, Nowhere $p = new Nowhere) {} }"), ["missingService Nowhere"])
		XCTAssertEqual(problems("class Users { function __construct(private Store $s) {} }"), ["ambiguousService Store Users, Orders, extra.store"])
		// Given by the configuration, by the container, not autowired, new, only in NEON, inherited from it.
		XCTAssertEqual(problems("class Users { function __construct(Nowhere $limit) {} }"), [])
		XCTAssertEqual(problems("class Orders { function __construct(Clock $c) {} }"), [])
		XCTAssertEqual(problems("class Users { function __construct(Hidden $h, Written $w, Late $l, Contract $c, Orders|Nowhere $u, Missing $x) {} }"), [])
		// No service, or one that is abstract.
		XCTAssertEqual(problems("class Other { function __construct(Nowhere $n) {} } abstract class Users { function __construct(Nowhere $n) {} }"), [])
		XCTAssertEqual(problems("class Users { #[\\Nette\\DI\\Attributes\\Inject] public Nowhere $n; /** @inject */ public Nowhere $m; public Nowhere $o; }"),
		               ["missingService Nowhere", "missingService Nowhere"])
		// The configuration may have changed what is ambiguous.
		XCTAssertEqual(problems("class Users { function __construct(Store $s) {} }", configDate: Date(timeIntervalSince1970: 200)), [])
	}

	func testNames() {
		XCTAssertEqual(NetteServices.name(at: 8, in: Array("a: @mail.mailer::send".utf8), isNEON: true), "mail.mailer")
		XCTAssertNil(NetteServices.name(at: 8, in: Array("a: @App\\Users".utf8), isNEON: true))
		XCTAssertEqual(NetteServices.name(at: 24, in: Array("<?php $c->getService('mail.mailer');".utf8), isNEON: false), "mail.mailer")
		XCTAssertNil(NetteServices.name(at: 16, in: Array("<?php $c->other('mail.mailer');".utf8), isNEON: false))
		XCTAssertTrue(NetteServices.containerFolders(for: "backend/config/a.neon").contains("backend/temp/cache/nette.configurator"))
	}
}
