import AppKit

/// The debugging commands of the Run menu.
extension DocumentWindow {
	@objc func debugFile(_ sender: Any?) { debug(tests: false) }
	@objc func debugFileTests(_ sender: Any?) { debug(tests: true) }
	@objc func debugTestAtCursor(_ sender: Any?) {
		if let target = testAtCursor() { return debug(target) }
		if hasVitest, let request = testRequestAtCursor() { debug(node: request) }
	}

	/// Asks for the arguments of the file's program, or of its tests in a test file, and
	/// debugs with them.
	@objc func debugWithArguments(_ sender: Any?) {
		guard let target = argumentsTarget() else { return }
		let store = DebugArguments()
		var text = store.text(of: target.directory, mode: target.mode)
		if target.mode == .tests { text = DebugArguments.testLine(remembered: text, pattern: testPattern()) }
		askArguments(for: target, text: text, remember: !store.isPrivate(target.directory, mode: target.mode))
	}

	/// Run › Listen for Xdebug Connections: waits for PHP of a browser request or a container.
	@objc func debugListen(_ sender: Any?) {
		guard let project, project.isTrusted else { return }
		if project.debugger.isListening { return project.debugger.stop() }
		guard saveBeforeRun(project) else { return }
		showDebugger()
		project.debugger.start(php: .listen)
	}

	/// Run › Debug in Browser…: asks for the page and starts it in a browser of its own profile.
	@objc func debugInBrowser(_ sender: Any?) {
		guard let project, project.isTrusted else { return }
		let browsers = BrowserTarget.browsers()
		guard !browsers.isEmpty else { return showRunProblem(Strings.debug.browserMissing) }
		askPage(BrowserTarget.last(for: project.url), browsers)
	}

	private func askPage(_ target: BrowserTarget, _ browsers: [BrowserTarget.Browser], problem: String? = nil) {
		let alert = NSAlert()
		alert.messageText = Strings.debug.inBrowser.trimmingCharacters(in: ["…"])
		alert.setWideText(problem ?? Strings.debug.browserDetail)
		let field = NSTextField(string: target.address), popup = NSPopUpButton()
		field.keepOnOneLine()
		field.setAccessibilityLabel(Strings.debug.browserAddress)
		popup.addItems(withTitles: browsers.map(\.name))
		popup.selectItem(at: browsers.firstIndex { $0.id == target.browser } ?? 0)
		popup.setAccessibilityLabel(Strings.debug.browser)
		let grid = NSGridView(views: [[NSTextField(labelWithString: Strings.debug.browserAddress), field], [NSTextField(labelWithString: Strings.debug.browser), popup]])
		grid.column(at: 0).xPlacement = .trailing
		grid.rowAlignment = .firstBaseline
		grid.rowSpacing = 8
		popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
		if let area = alert.accessoryView {
			let height = grid.fittingSize.height, width = max(area.frame.width, 440)
			for view in area.subviews { view.setFrameOrigin(NSPoint(x: view.frame.minX, y: height + 12)) }
			area.setFrameSize(NSSize(width: width, height: area.frame.height + height + 12))
			grid.frame = NSRect(x: 4, y: 0, width: width - 4, height: height)
			area.addSubview(grid)
		}
		alert.addButton(withTitle: Strings.debug.start)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard response == .alertFirstButtonReturn, let self, let project = self.project, project.isTrusted else { return }
				let browser = browsers[max(0, popup.indexOfSelectedItem)]
				var target = BrowserTarget(address: field.stringValue, browser: browser.id)
				guard let page = BrowserTarget.page(field.stringValue) else {
					// After this sheet is gone.
					return DispatchQueue.main.async { self.askPage(target, browsers, problem: Strings.debug.invalidAddress) }
				}
				target.address = page
				target.save(for: project.url)
				guard self.saveBeforeRun(project) else { return }
				self.showDebugger()
				project.debugger.start(target, in: browser)
			}
		}
	}

	/// Run › Stop on PHP Exceptions, remembered for the project.
	@objc func debugExceptions(_ sender: Any?) { project?.debugger.stopsOnExceptions.toggle() }

	@objc func debugContinue(_ sender: Any?) { project?.debugger.step(.resume) }
	@objc func debugPause(_ sender: Any?) { project?.debugger.pause() }
	@objc func debugStepOver(_ sender: Any?) { project?.debugger.step(.over) }
	@objc func debugStepInto(_ sender: Any?) { project?.debugger.step(.into) }
	@objc func debugStepOut(_ sender: Any?) { project?.debugger.step(.out) }
	@objc func debugStop(_ sender: Any?) { project?.debugger.stop() }

	/// Whether a debugging item applies, nil for other actions.
	func validateDebugItem(_ action: Selector?, item: NSMenuItem? = nil) -> Bool? {
		let state = project?.debugger.state ?? .idle
		let isPaused = if case .paused = state { true } else { false }
		switch action {
		case #selector(debugFile(_:)): return debugTarget(tests: false) != nil || phpFile != nil || script != nil
		case #selector(showXdebugCheck(_:)), #selector(debugInBrowser(_:)): return project?.isTrusted == true
		case #selector(debugListen(_:)):
			item?.state = project?.debugger.isListening == true ? .on : .off
			return project?.isTrusted == true && (state == .idle || project?.debugger.isListening == true)
		case #selector(debugExceptions(_:)):
			item?.state = project?.debugger.stopsOnExceptions == true ? .on : .off
			return project?.isTrusted == true
		case #selector(debugFileTests(_:)): return debugTarget(tests: true) != nil || hasVitest
		case #selector(debugTestAtCursor(_:)): return testAtCursor() != nil || hasVitest && testRequestAtCursor() != nil
		case #selector(debugWithArguments(_:)): return argumentsTarget() != nil
		case #selector(debugContinue(_:)), #selector(debugStepOver(_:)), #selector(debugStepInto(_:)),
		     #selector(debugStepOut(_:)):
			return isPaused
		case #selector(debugPause(_:)): return project?.debugger.canPause == true
		case #selector(debugStop(_:)): return state != .idle
		default: return nil
		}
	}

	/// The PHP file of the editor, when it is the project's and debugging is allowed.
	private var phpFile: URL? {
		guard let project, project.isTrusted, let url = document.url, project.contains(url),
		      url.pathExtension.lowercased() == "php" else { return nil }
		return url
	}

	/// The file of the editor, when Node runs it.
	private var script: URL? {
		guard let project, project.isTrusted, let url = document.url, project.contains(url), ProjectRun.isScript(url) else { return nil }
		return url
	}

	private var hasVitest: Bool {
		guard let project, project.isTrusted, let url = document.url, project.contains(url) else { return false }
		return ProjectRun.isVitest(url, root: project.url)
	}

	private func debugTarget(tests: Bool) -> DebugTarget? {
		guard let project, project.isTrusted, let url = document.url, project.contains(url) else { return nil }
		return DebugTarget(file: url, tests: tests)
	}

	private var isTestFile: Bool { document.url?.lastPathComponent.hasSuffix("_test.go") == true }

	private func argumentsTarget() -> DebugTarget? { debugTarget(tests: isTestFile) }

	/// The `-test.run` pattern of the test at the caret.
	private func testPattern() -> String? {
		let editor = focusedPane.editor, rope = editor.document.rope
		return GoTestLocator.pattern(in: rope.string, line: rope.line(containing: editor.caret))
	}

	private func testAtCursor() -> DebugTarget? {
		guard isTestFile, debugTarget(tests: true) != nil, let url = document.url else { return nil }
		let editor = focusedPane.editor, rope = editor.document.rope
		return DebugTarget.test(in: rope.string, line: rope.line(containing: editor.caret), file: url)
	}

	private func debug(tests: Bool) {
		if !tests, let file = phpFile, let project, saveBeforeRun(project) {
			showDebugger()
			return project.debugger.start(php: .file(file, arguments: []))
		}
		if !tests, let script { return debug(node: .file(script)) }
		if tests, hasVitest, let url = document.url { return debug(node: .testFile(url)) }
		guard let target = debugTarget(tests: tests) else { return }
		if tests { return debug(target) }
		let store = DebugArguments()
		// Saved only when it could be split.
		debug(target.with(arguments: DebugArguments.split(store.text(of: target.directory)) ?? [],
		                  hidden: store.isPrivate(target.directory)))
	}

	func debug(_ target: DebugTarget) {
		guard let project, project.isTrusted, saveBeforeRun(project) else { return }
		showDebugger()
		project.debugger.start(target)
	}

	func debug(node request: ProjectRun.Request) {
		guard let project, project.isTrusted, saveBeforeRun(project) else { return }
		showDebugger()
		project.debugger.start(node: request)
	}

	private func askArguments(for target: DebugTarget, text: String, remember: Bool, problem: String? = nil) {
		let alert = NSAlert()
		let folder = target.directory.lastPathComponent
		alert.messageText = target.mode == .tests ? Strings.debug.testArgumentsTitle(folder: folder)
			: Strings.debug.argumentsTitle(folder: folder)
		alert.informativeText = problem ?? (target.mode == .tests ? Strings.debug.testArgumentsDetail
			: Strings.debug.argumentsDetail)
		let field = NSTextField(string: text)
		field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
		field.setAccessibilityLabel(Strings.debug.arguments)
		let box = NSButton(checkboxWithTitle: Strings.debug.rememberArguments, target: nil, action: nil)
		box.state = remember ? .on : .off
		field.frame = NSRect(x: 0, y: 26, width: 420, height: 24)
		box.frame = NSRect(x: 0, y: 0, width: 420, height: 20)
		let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 50))
		accessory.addSubview(field)
		accessory.addSubview(box)
		alert.accessoryView = accessory
		alert.addButton(withTitle: Strings.debug.start)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard response == .alertFirstButtonReturn, let self else { return }
				let text = field.stringValue.trimmingCharacters(in: .whitespaces), remember = box.state == .on
				guard let arguments = DebugArguments.split(text) else {
					// After this sheet is gone.
					DispatchQueue.main.async {
						self.askArguments(for: target, text: text, remember: remember,
						                  problem: Strings.debug.argumentsUnclosed)
					}
					return
				}
				DebugArguments().set(text, of: target.directory, mode: target.mode, remember: remember)
				self.debug(target.with(arguments: arguments, hidden: !remember))
			}
		}
	}
}
