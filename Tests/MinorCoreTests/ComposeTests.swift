import XCTest
@testable import MinorIDE

final class ComposeTests: XCTestCase {
	private let root = URL(fileURLWithPath: "/tmp/shop")

	func testServicesAndWhatReachesOutOfThem() throws {
		let config = """
		{"services": {
		  "web": {"secrets": [{"source": "key"}], "volumes": [{"type": "bind", "source": "/tmp/shop/www", "target": "/var/www"},
		                      {"type": "volume", "source": "data", "target": "/data"}]},
		  "admin": {"privileged": true, "network_mode": "host", "cap_add": ["SYS_ADMIN"],
		            "devices": [{"source": "/dev/fuse"}], "security_opt": ["seccomp:unconfined"],
		            "volumes": [{"type": "bind", "source": "/var/run/docker.sock", "target": "/var/run/docker.sock"},
		                        {"type": "volume", "source": "home", "target": "/h"}]}
		}, "volumes": {"data": {}, "home": {"driver_opts": {"type": "none", "o": "bind", "device": "/Users/x"}}},
		 "secrets": {"key": {"file": "/Users/x/.ssh/id"}}}
		"""
		let services = try XCTUnwrap(Compose.services(config: Data(config.utf8), root: root))
		XCTAssertEqual(services.map(\.name), ["admin", "web"])
		XCTAssertEqual(services[0].risks, [
			.privileged, .host("network_mode"), .capability("SYS_ADMIN"), .device("/dev/fuse"),
			.unconfined("seccomp:unconfined"), .mount("/var/run/docker.sock"), .mount("/Users/x"),
		])
		XCTAssertEqual(services[1].risks, [.mount("/Users/x/.ssh/id")])
		XCTAssertEqual(services[1].mounts, [.init(source: "/tmp/shop/www", target: "/var/www")])
		XCTAssertNil(Compose.services(config: Data("no".utf8), root: root))
	}

	func testHooksAndBuildSettingsReachingOut() throws {
		let config = """
		{"services": {
		  "a": {"post_start": [{"command": ["x"], "privileged": true}], "volumes_from": ["b", "container:other"],
		        "device_cgroup_rules": ["c 1:3 mr"]},
		  "b": {"build": {"context": "/tmp/shop", "privileged": true, "network": "host", "entitlements": ["security.insecure"]}}
		}}
		"""
		let services = try XCTUnwrap(Compose.services(config: Data(config.utf8), root: root))
		XCTAssertEqual(services[0].risks, [.privileged, .device("c 1:3 mr"), .mount("container:other")])
		XCTAssertEqual(services[1].risks, [.privileged, .host("build.network"), .unconfined("security.insecure")])
	}

	func testBuildsAndProvidersReachingOut() throws {
		let config = """
		{"services": {
		  "app": {"build": {"context": "/tmp/shop", "additional_contexts": {"c": "/Users/x/src", "d": "docker-image://alpine"},
		                    "ssh": {"default": null}, "secrets": [{"source": "key"}]}},
		  "ai": {"provider": {"type": "model"}},
		  "ok": {"build": {"context": "/tmp/shop/app"}}
		}, "secrets": {"key": {"file": "/Users/x/.ssh/id"}}}
		"""
		let services = try XCTUnwrap(Compose.services(config: Data(config.utf8), root: root))
		XCTAssertEqual(services.map(\.name), ["ai", "app", "ok"])
		XCTAssertEqual(services[0].risks, [.provider("model")])
		XCTAssertEqual(services[1].risks, [.build("/Users/x/src"), .sshAgent, .mount("/Users/x/.ssh/id")])
		XCTAssertEqual(services[2].risks, [])
	}

	func testStateOfContainersAsLinesOrArray() {
		let line = #"{"Service":"web","State":"running","Status":"Up 2 minutes","Publishers":"#
			+ #"[{"PublishedPort":8080,"TargetPort":80},{"PublishedPort":8080,"TargetPort":80},{"PublishedPort":0,"TargetPort":9}]}"#
		let stopped = #"{"Service":"web","State":"exited","Status":"Exited (0)"}"#
		for text in [stopped + "\n" + line + "\n", "[" + stopped + "," + line + "]"] {
			var services = [Compose.Service(name: "db"), Compose.Service(name: "web")]
			Compose.apply(containers: Data(text.utf8), to: &services)
			XCTAssertNil(services[0].state)
			XCTAssertTrue(services[1].isRunning)
			XCTAssertEqual(services[1].status, "Up 2 minutes")
			XCTAssertEqual(services[1].ports, ["8080→80"])
		}
	}

	func testContainersImagesAndUsage() {
		let containers = DockerTool.containers(Data(#"""
		{"ID":"b","Names":"old","State":"exited","Status":"Exited (0)","Image":"x"}
		{"ID":"a","Names":"web","State":"running","Status":"Up","Image":"nginx","Ports":"80/tcp"}
		"""#.utf8))
		XCTAssertEqual(containers.map(\.name), ["web", "old"])
		XCTAssertFalse(containers[1].isActive)
		let images = DockerTool.images(Data(#"""
		{"ID":"1","Repository":"nginx","Tag":"alpine","Size":"93MB"}
		{"ID":"2","Repository":"<none>","Tag":"<none>"}
		"""#.utf8))
		XCTAssertEqual(images.map(\.reference), ["2", "nginx:alpine"])
		let usage = DockerTool.usage(Data(#"{"ID":"a","CPUPerc":"1.5%","MemUsage":"3MiB / 4GiB"}"#.utf8))
		XCTAssertEqual(usage["a"], DockerUsage(processor: "1.5%", memory: "3MiB"))
	}

	func testPathsOfPHPInAContainer() throws {
		var service = Compose.Service(name: "php")
		XCTAssertNil(PHPContainer(docker: "/bin/docker", service: service, root: root))
		service.mounts = [.init(source: "/tmp", target: "/srv/"), .init(source: "/tmp/shop/log", target: "/var/log/app")]
		let php = try XCTUnwrap(PHPContainer(docker: "/bin/docker", service: service, root: root))
		XCTAssertEqual(php.directory, "/srv/shop")
		XCTAssertEqual(php.containerPath("/tmp/shop/log/a"), "/var/log/app/a")
		XCTAssertNil(php.containerPath("/tmp/other"))
		XCTAssertEqual(php.arguments("/tmp/shop/vendor/bin/tester", ["-C", "/tmp/shop/tests"], terminal: false),
		               ["compose", "exec", "-T", "--workdir", "/srv/shop", "php", "/srv/shop/vendor/bin/tester", "-C",
		                "/srv/shop/tests"])
		XCTAssertEqual(php.hostText(#"file="/srv/shop/a.php" in /var/log/app/x(1) /my/srv/shop/b /srv/shopping"#),
		               #"file="/tmp/shop/a.php" in /tmp/shop/log/x(1) /my/srv/shop/b /tmp/shopping"#)
	}

	func testCommandsOfPHPInAContainer() throws {
		var service = Compose.Service(name: "web")
		service.mounts = [.init(source: "/tmp/shop", target: "/app")]
		var command = ProjectRun.Command(title: "PHPUnit", executable: "/tmp/shop/vendor/bin/phpunit", arguments: [],
		                                 directory: root, suite: .phpunit)
		XCTAssertTrue(command.needsPHP)
		command.container = PHPContainer(docker: "/bin/docker", service: service, root: root)
		let started = command.reporting(to: URL(fileURLWithPath: "/tmp/report")).contained()
		XCTAssertEqual(started.executable, "/bin/docker")
		XCTAssertEqual(started.arguments, ["compose", "exec", "--workdir", "/app", "web", "/app/vendor/bin/phpunit",
		                                   "--log-junit", "/tmp/report"])
	}
}
