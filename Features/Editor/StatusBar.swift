import AppKit

/// Bar under the editor (plan: UX › Stavový řádek). On the left the bottom panel button, Restricted
/// Mode and the path to the caret. On the right problems, cursor position, language, indentation,
/// line endings and encoding (the last four menus that change them). Shows the focused pane's file.
@MainActor
final class StatusBar: NSView {
	weak var owner: DocumentWindow? {
		didSet { path.owner = owner }
	}
	private let position = StatusBar.button()
	private let language = StatusBar.popUp(Strings.statusBar.language)
	private let readOnly = NSTextField(labelWithString: Strings.statusBar.readOnly)
	private let lineEnding = StatusBar.popUp(Strings.settings.lineEndings.titleCased)
	private let indentation = StatusBar.popUp(Strings.format.indentation)
	private let encoding = StatusBar.popUp(Strings.format.encoding)
	private let restricted = StatusBar.button()
	/// Language server progress, start, crash or a missing install (hidden while it runs idle).
	private let languageServer = NSButton()
	/// The runs of GitHub Actions that the last push started, hidden without any.
	private let runs = StatusBar.button()
	/// Shows or hides the bottom panel (project windows only).
	private let bottomPanel = NSButton()
	private let path = PathBar()
	/// Errors and warnings of the project, hidden when there are none.
	private let problems = StatusBar.button()
	/// Before the path, and after the problems: hidden with what they set apart.
	private let pathDivider = StatusBar.divider()
	private let problemsDivider = StatusBar.divider()
	private var updatePending = false

	init() {
		super.init(frame: .zero)
		let separator = NSBox()
		separator.boxType = .separator
		for label in [readOnly] {
			label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
			label.textColor = .secondaryLabelColor
			label.lineBreakMode = .byTruncatingTail
		}
		// The path gives way before the position.
		position.setContentCompressionResistancePriority(.defaultLow + 200, for: .horizontal)
		position.toolTip = Strings.menu.goToLine
		position.target = self
		position.action = #selector(goToLine(_:))
		problems.toolTip = Strings.menu.showProblems
		problems.target = self
		problems.action = #selector(showProblems(_:))
		problems.isHidden = true
		problemsDivider.isHidden = true
		restricted.title = Strings.statusBar.restrictedMode
		restricted.image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: nil)
		restricted.contentTintColor = .systemOrange
		restricted.target = self
		restricted.action = #selector(trustProject(_:))
		restricted.toolTip = Strings.statusBar.restrictedModeHint

		bottomPanel.image = NSImage(systemSymbolName: "rectangle.bottomthird.inset.filled", accessibilityDescription: Strings.panel.bottomPanel)
		bottomPanel.setButtonType(.momentaryChange)
		bottomPanel.symbolConfiguration = .init(pointSize: 14, weight: .regular)
		bottomPanel.contentTintColor = .secondaryLabelColor
		bottomPanel.isBordered = false
		bottomPanel.controlSize = .small
		bottomPanel.target = self
		bottomPanel.action = #selector(toggleBottomPanel(_:))
		bottomPanel.isHidden = true
		setBottomPanelShown(false)

		languageServer.isBordered = false
		languageServer.controlSize = .small
		languageServer.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		languageServer.imagePosition = .imageLeading
		languageServer.lineBreakMode = .byTruncatingTail
		languageServer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		languageServer.target = self
		languageServer.action = #selector(languageServerClicked(_:))
		languageServer.isHidden = true

		runs.target = self
		runs.action = #selector(runsClicked(_:))
		runs.isHidden = true

		// Takes the free width, so what holds for the file stays at the right edge.
		let space = NSView()
		space.setContentHuggingPriority(.init(1), for: .horizontal)
		space.setContentCompressionResistancePriority(.init(1), for: .horizontal)
		// Left: where the caret is. Right: the file's state, position, language and format.
		let format = NSStackView(views: [indentation, lineEnding, encoding])
		format.spacing = 10
		format.setHuggingPriority(.required, for: .horizontal)
		let row = NSStackView(views: [bottomPanel, restricted, pathDivider, path, space, languageServer, runs, readOnly,
		                              problems, problemsDivider, position, Self.divider(), language, Self.divider(), format])
		row.distribution = .fill
		row.spacing = 12
		row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 6)
		for view in [separator, row] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			addSubview(view)
		}
		NSLayoutConstraint.activate([
			separator.topAnchor.constraint(equalTo: topAnchor),
			separator.leadingAnchor.constraint(equalTo: leadingAnchor),
			separator.trailingAnchor.constraint(equalTo: trailingAnchor),
			row.topAnchor.constraint(equalTo: separator.bottomAnchor),
			row.leadingAnchor.constraint(equalTo: leadingAnchor),
			row.trailingAnchor.constraint(equalTo: trailingAnchor),
			row.bottomAnchor.constraint(equalTo: bottomAnchor),
			heightAnchor.constraint(equalToConstant: 30),
		])
		setContentHuggingPriority(.required, for: .vertical)
		setAccessibilityElement(true)
		setAccessibilityRole(.group)
		setAccessibilityLabel(Strings.statusBar.statusBar)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	/// What the bar shows, for snapshot runs.
	var summary: String {
		[restricted.isHidden ? "" : restricted.title, path.summary, position.title,
		 languageServer.isHidden ? "" : languageServer.title, runs.isHidden ? "" : runs.title, readOnly.isHidden ? "" : readOnly.stringValue, language.itemTitle(at: 0),
		 lineEnding.titleOfSelectedItem ?? lineEnding.itemTitle(at: 0), indentation.itemTitle(at: 0), encoding.itemTitle(at: 0)]
			.filter { !$0.isEmpty }.joined(separator: " | ")
	}

	/// A short vertical line between groups.
	private static func divider() -> NSBox {
		let box = NSBox()
		box.boxType = .separator
		box.widthAnchor.constraint(equalToConstant: 1).isActive = true
		box.heightAnchor.constraint(equalToConstant: 12).isActive = true
		return box
	}

	/// A borderless button that looks like the labels of the bar.
	private static func button() -> NSButton {
		let button = NSButton()
		style(button)
		return button
	}

	private static func style(_ button: NSButton) {
		button.title = ""
		button.isBordered = false
		button.controlSize = .small
		button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		button.imagePosition = .imageLeading
		button.contentTintColor = .secondaryLabelColor
		button.lineBreakMode = .byTruncatingTail
	}

	func setProblems(errors: Int, warnings: Int) {
		problems.isHidden = errors + warnings == 0
		problemsDivider.isHidden = problems.isHidden
		let title = NSMutableAttributedString()
		let font = NSFont.systemFont(ofSize: 12, weight: .medium)
		for (count, severity) in [(errors, EditorDiagnostic.Severity.error), (warnings, .warning)] where count > 0 {
			let icon = NSTextAttachment()
			if let image = HoverController.severityIcon(severity, size: 15) {
				icon.image = image
				icon.bounds = NSRect(x: 0, y: ((font.capHeight - image.size.height) / 2).rounded(), width: image.size.width, height: image.size.height)
			}
			if title.length > 0 { title.append(NSAttributedString(string: "   ")) }
			title.append(NSAttributedString(attachment: icon))
			title.append(NSAttributedString(string: " \(count)"))
		}
		title.addAttributes([.font: font, .foregroundColor: NSColor.labelColor],
		                    range: NSRange(location: 0, length: title.length))
		problems.attributedTitle = title
		problems.setAccessibilityLabel([errors > 0 ? Strings.problems.errorCount(count: errors) : "",
		                                warnings > 0 ? Strings.problems.warningCount(count: warnings) : ""]
			.filter { !$0.isEmpty }.joined(separator: ", "))
	}

	@objc private func goToLine(_ sender: Any?) { owner?.goToLine(sender) }
	@objc private func showProblems(_ sender: Any?) { owner?.showProblems(sender) }

	/// A borderless pull-down: its first item is the title showing the current value.
	private static func popUp(_ name: String) -> NSPopUpButton {
		let button = NSPopUpButton(frame: .zero, pullsDown: true)
		button.isBordered = false
		button.controlSize = .small
		button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		button.setAccessibilityLabel(name)
		return button
	}

	/// Called on every caret move or edit: only the position changes, once per run loop turn
	/// (the menus are rebuilt by `update` when the file or its format changes).
	func setNeedsUpdate() {
		guard !updatePending else { return }
		updatePending = true
		RunLoop.main.perform { [weak self] in
			MainActor.assumeIsolated {
				self?.updatePending = false
				self?.updatePosition()
			}
		}
	}

	private func updatePosition() {
		guard let owner else { return }
		path.update()
		let text = Self.position(owner.focusedPane.editor)
		if position.title != text { position.title = text }
	}

	func update() {
		guard let owner else { return }
		let pane = owner.focusedPane, doc = pane.document, format = doc.format
		updatePosition()
		let current = doc.text.language?.name
		var languages: [(String, Bool, Selector, Any)] = [(Strings.format.plainText, current == nil, #selector(setLanguage(_:)), "")]
		languages += SyntaxLanguage.all.map { ($0.name, $0.name == current, #selector(setLanguage(_:)), $0.name as Any) }
		fill(language, title: current ?? Strings.format.plainText, languages)
		if let url = doc.url, LanguageChoices.choice(forPath: url.path) != nil {
			language.menu?.addItem(.separator())
			language.menu?.addItem(withTitle: Strings.statusBar.byFileName, action: #selector(forgetLanguage(_:)), keyEquivalent: "").target = self
		}
		language.isEnabled = !doc.text.isSimplified
		restricted.isHidden = owner.project.map { $0.isTrusted } ?? true
		pathDivider.isHidden = owner.project == nil // nothing before the path of a loose file
		readOnly.isHidden = !doc.text.isReadOnly
		readOnly.toolTip = doc.isLossy ? Strings.statusBar.undecodableReadOnly : Strings.statusBar.largeFileReadOnly
		lineEnding.isEnabled = !doc.text.isReadOnly
		encoding.isEnabled = !doc.text.isReadOnly

		let eol = doc.mixedLineEndings ? Strings.statusBar.mixedLineEndings(lineEnding: format.lineEnding.label) : format.lineEnding.label
		fill(lineEnding, title: eol, [(Strings.format.lineEndingLF, "lf"), (Strings.format.lineEndingCRLF, "crlf"), (Strings.format.lineEndingCR, "cr")]
			.map { ($0.0, $0.1 == format.lineEnding.rawValue && !doc.mixedLineEndings, #selector(setLineEnding(_:)), $0.1 as Any) })

		let tabs = format.indentStyle == .tab
		var indent: [(String, Bool, Selector, Any)] = [(Strings.format.tabs, tabs, #selector(setIndent(_:)), 0)]
		indent += [2, 4].map { (Strings.statusBar.indentSpaces(size: $0), !tabs && format.indentSize == $0, #selector(setIndent(_:)), $0 as Any) }
		indent += [2, 4, 8].map { (Strings.statusBar.tabWidthValue(width: $0), format.tabWidth == $0, #selector(setTabWidth(_:)), $0 as Any) }
		fill(indentation, title: tabs ? Strings.statusBar.tabsWithWidth(width: format.tabWidth) : Strings.format.spaceCount(count: format.indentSize), indent)
		indentation.menu?.insertItem(.separator(), at: 4)
		indentation.menu?.addItem(.separator())
		indentation.menu?.addItem(withTitle: Strings.format.convertIndentation, action: #selector(EditorView.convertIndentation(_:)), keyEquivalent: "")
			.target = pane.editor

		fill(encoding, title: format.charset.rawValue.uppercased(), Charset.allCases.map {
			($0.rawValue.uppercased(), $0 == format.charset, #selector(setCharset(_:)), $0.rawValue as Any)
		})
		encoding.toolTip = Strings.statusBar.encodingHint
	}

	private func fill(_ button: NSPopUpButton, title: String, _ items: [(String, Bool, Selector, Any)]) {
		let menu = NSMenu()
		menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
		for (name, on, action, value) in items {
			let item = menu.addItem(withTitle: name, action: action, keyEquivalent: "")
			item.target = self
			item.state = on ? .on : .off
			item.representedObject = value
		}
		button.menu = menu
	}

	/// "Line 3, Column 7", plus the selected length or the number of cursors.
	static func position(_ editor: EditorView) -> String {
		let rope = editor.rope, selections = editor.selections
		let primary = selections.primary
		let line = rope.line(containing: primary.head)
		let column = rope.utf16Offset(ofByte: primary.head) - rope.utf16Offset(ofByte: rope.offset(ofLine: line)) + 1
		var text = Strings.statusBar.lineColumn(line: line + 1, column: column)
		if selections.count > 1 {
			text += " · " + Strings.statusBar.cursorCount(count: selections.count)
		} else if !primary.isEmpty {
			let length = rope.utf16Offset(ofByte: primary.range.upperBound) - rope.utf16Offset(ofByte: primary.range.lowerBound)
			text += " · " + Strings.statusBar.selectedCharacters(count: length)
		}
		return text
	}

	// MARK: Actions (the focused pane's file)

	@objc private func setLanguage(_ sender: NSMenuItem) {
		guard let name = sender.representedObject as? String else { return }
		owner?.chooseLanguage(SyntaxLanguage.all.first { $0.name == name })
	}

	@objc private func forgetLanguage(_ sender: Any?) { owner?.forgetLanguageChoice() }

	@objc private func setLineEnding(_ sender: NSMenuItem) {
		guard let raw = sender.representedObject as? String, let value = LineEnding(rawValue: raw) else { return }
		owner?.setLineEnding(value)
	}

	@objc private func setIndent(_ sender: NSMenuItem) {
		guard let owner, let size = sender.representedObject as? Int else { return }
		owner.setIndent(style: size == 0 ? .tab : .space, size: size == 0 ? owner.format.indentSize : size)
	}

	@objc private func setTabWidth(_ sender: NSMenuItem) {
		if let width = sender.representedObject as? Int { owner?.setTabWidth(width) }
	}

	@objc private func setCharset(_ sender: NSMenuItem) {
		guard let raw = sender.representedObject as? String, let charset = Charset(rawValue: raw) else { return }
		owner?.document.setCharset(charset)
	}

	/// Called by the window whenever the bottom panel is shown or hidden.
	func setBottomPanelShown(_ shown: Bool) {
		bottomPanel.isHidden = owner?.project == nil
		bottomPanel.toolTip = shown ? Strings.panel.hideBottomPanel : Strings.panel.showBottomPanel
		bottomPanel.setAccessibilityLabel(bottomPanel.toolTip)
	}

	/// The bottom panel button in window coordinates, nil when hidden (snapshot checks).
	var bottomPanelButtonFrame: NSRect? {
		bottomPanel.isHidden ? nil : bottomPanel.convert(bottomPanel.bounds, to: nil)
	}

	@objc private func toggleBottomPanel(_ sender: Any?) { owner?.toggleBottomPanel(sender) }

	/// Shows a language server when something is worth seeing: work in progress, starting, a crash or a
	/// missing install (which the click offers to install).
	func updateLanguageServer() {
		guard let services = owner?.project?.languageServers.shown, services.needsAttention else {
			languageServer.isHidden = true
			return
		}
		let status = services.status, name = services.kind.name
		var title: String?, isProblem = false
		switch status {
		case .idle, .locating, .server(.stopped):
			break
		case .missing(let canInstall):
			title = canInstall ? Strings.menu.installServer(name: name) : Strings.statusBar.serverNotInstalled(name: name)
			isProblem = true
		case .installing:
			title = Strings.statusBar.installingServer(name: name)
		case .server(.starting), .server(.restarting):
			title = Strings.statusBar.startingServer(name: name)
		case .server(.running):
			title = services.progress.text.map { name + ": " + $0 }
		case .server(.failed):
			title = Strings.statusBar.serverStopped(name: name)
			isProblem = true
		}
		languageServer.isHidden = title == nil
		languageServer.title = title ?? ""
		languageServer.image = isProblem ? NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil) : nil
		languageServer.contentTintColor = isProblem ? .systemOrange : .secondaryLabelColor
		languageServer.toolTip = name + " — " + LanguageServersPanel.describe(services)
	}

	@objc private func languageServerClicked(_ sender: Any?) {
		guard let owner, let services = owner.project?.languageServers.shown else { return }
		if services.status == .missing(canInstall: true) {
			LanguageServersPanel.confirmInstall(services, in: owner.window)
		} else {
			owner.project?.languageServersPanel.show(services)
			owner.showLanguageServers()
		}
	}

	func updateRuns() {
		guard let watch = owner?.project?.runWatch, let state = watch.state else { return runs.isHidden = true }
		runs.isHidden = false
		runs.title = Strings.actions.title + ": " + ActionsWindow.name(state)
		runs.image = ActionsWindow.icon(state)
		runs.contentTintColor = state.isFinished ? ActionsWindow.color(state) : .secondaryLabelColor
		runs.toolTip = watch.names.joined(separator: "\n")
	}

	@objc private func runsClicked(_ sender: Any?) {
		guard let owner, let watch = owner.project?.runWatch else { return }
		let commit = watch.commit
		watch.seen()
		owner.withGitPanel { $0.showActions(commit: commit) }
	}

	@objc private func trustProject(_ sender: Any?) { owner?.toggleProjectTrust(sender) }
}
