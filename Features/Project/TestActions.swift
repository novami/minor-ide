import AppKit

/// Single tests: their marks in the gutter, running one and the way between a class and its test.
extension Project {
	/// Marks the tests of a test file. It only reads the text, so it works in Restricted Mode too.
	func findTests(in doc: FileDocument) {
		guard let url = doc.url, !doc.text.isSimplified, contains(url), ProjectRun.canTest(file: url, root: self.url),
		      url.pathExtension != "go" || url.lastPathComponent.hasSuffix("_test.go") else { return }
		guard doc.text.testFinder == nil else { return }
		let name = url.lastPathComponent
		doc.text.testFinder = { TestPoint.points(in: $0, file: name) }
	}

	/// Has a YAML or JSON file compared with the schema for its place, or one of the project it names.
	func checkData(of doc: FileDocument) {
		guard let url = doc.url, contains(url), doc.text.dataCheck == nil, ["yml", "yaml", "json"].contains(url.pathExtension.lowercased()) else { return }
		let root = self.url.resolvingSymlinksInPath().path + "/", path = String(url.standardizedFileURL.path.dropFirst(self.url.standardizedFileURL.path.count + 1))
		doc.text.dataCheck = DataCheck(path: path) { name in
			let file = url.deletingLastPathComponent().appendingPathComponent(name).resolvingSymlinksInPath()
			return file.path.hasPrefix(root) ? BoundedRead.data(file) : nil
		}
	}

	/// The tests of a file, or what a test tests, found by the names of the project's files.
	func testCounterparts(for doc: FileDocument) -> LocalDefinitions? {
		guard let url = doc.url, contains(url), ["go", "php", "phpt"].contains(url.pathExtension) || NodePackage.scripts.contains(url.pathExtension) else { return nil }
		let paths = paths, root = self.url.standardizedFileURL.path
		let own = url.standardizedFileURL.path
		guard own.hasPrefix(root + "/") else { return nil }
		let relative = String(own.dropFirst(root.count + 1))
		return { _, _ in
			await Task.detached(priority: .userInitiated) {
				let files: [String]
				if url.pathExtension == "go" {
					let folder = (relative as NSString).deletingLastPathComponent
					files = ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? [])
						.map { (folder as NSString).appendingPathComponent($0) }
				} else {
					files = await withCheckedContinuation { done in paths.whenReady { done.resume(returning: paths.trackedFiles()) } }
				}
				return TestPoint.counterparts(of: relative, among: files).prefix(30).compactMap { path in
					let file = URL(fileURLWithPath: root).appendingPathComponent(path)
					guard let text = BoundedRead.text(file) else { return nil }
					let rope = Rope(text)
					// Where its class starts, else the top.
					let name = (path as NSString).lastPathComponent.prefix { $0 != "." }
					let start = text.range(of: #"(?m)^[a-z ]*\b(class|interface|trait|enum) +(?="# + name + #"\b)"#, options: .regularExpression)
						.map { text.utf8.distance(from: text.startIndex, to: $0.upperBound) } ?? 0
					return NavigationTarget(url: file, bytes: start..<start, in: rope)
				}
			}.value
		}
	}
}

extension DocumentWindow {
	/// The commands of a test that starts on the line.
	func testMenuItems(line: Int, in doc: FileDocument?) -> [NSMenuItem] {
		guard let doc, let url = doc.url, let point = doc.text.testPoints.first(where: { $0.line == line }) else { return [] }
		var items = [item(Strings.run.runNamed(name: point.name), #selector(runTestOfItem(_:)), point.request(in: url))]
		if !point.isClass, url.pathExtension == "go", let target = DebugTarget.test(in: doc.text.rope.string, line: line, file: url) {
			let debug = NSMenuItem(title: Strings.runConfiguration.debugNamed(name: point.name), action: #selector(debugTestOfItem(_:)), keyEquivalent: "")
			debug.target = self
			debug.representedObject = target
			items.append(debug)
		} else if point.pattern != nil {
			items.append(item(Strings.runConfiguration.debugNamed(name: point.name), #selector(debugTestOfItem(_:)), point.request(in: url)))
		}
		return items + [.separator()]
	}

	private func item(_ title: String, _ action: Selector, _ request: ProjectRun.Request) -> NSMenuItem {
		let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
		item.target = self
		item.representedObject = request
		return item
	}

	@objc func runTestOfItem(_ sender: NSMenuItem) {
		if let request = sender.representedObject as? ProjectRun.Request { run(request) }
	}

	@objc func debugTestOfItem(_ sender: NSMenuItem) {
		if let target = sender.representedObject as? DebugTarget { debug(target) }
		if let request = sender.representedObject as? ProjectRun.Request { debug(node: request) }
	}

	/// The test around the caret of the focused pane: the last one that starts above it.
	func testRequestAtCursor() -> ProjectRun.Request? {
		guard let project, project.isTrusted, let url = document.url else { return nil }
		let editor = focusedPane.editor
		let line = editor.rope.line(containing: editor.caret)
		return editor.document.testPoints.last { $0.line <= line }.map { $0.request(in: url) }
	}
}
