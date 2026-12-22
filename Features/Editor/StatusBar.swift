import AppKit

/// Bar under the editor (plan: UX › Stavový řádek): Restricted Mode, Git branch, problems and cursor
/// position on the left, each a button. Language, line endings, indentation and encoding (each a menu
/// that changes it) on the right. Shows the focused pane's file.
@MainActor
final class StatusBar: NSView {
	weak var owner: DocumentWindow?
	private let position = StatusBar.button()
	private let language = NSTextField(labelWithString: "")
	private let readOnly = NSTextField(labelWithString: Strings.statusBar.readOnly)
	private let lineEnding = StatusBar.popUp(Strings.settings.lineEndings.titleCased)
	private let indentation = StatusBar.popUp(Strings.format.indentation)
	private let encoding = StatusBar.popUp(Strings.format.encoding)
	private let restricted = StatusBar.button()
	/// gopls progress, start, crash or a missing install (hidden while it runs idle).
	private let languageServer = NSButton()
	/// Shows or hides the bottom panel (project windows only). Lit while it is shown.
	private let bottomPanel = NSButton()
	/// Checked-out Git branch (trusted project in a repository only).
	private let branch: NSButton = {
		let button = PointingButton()
		StatusBar.style(button)
		return button
	}()
	/// Errors and warnings of the project, hidden when there are none.
	private let problems = StatusBar.button()
	private var updatePending = false

	init() {
		super.init(frame: .zero)
		let separator = NSBox()
		separator.boxType = .separator
		for label in [language, readOnly] {
			label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
			label.textColor = .secondaryLabelColor
			label.lineBreakMode = .byTruncatingTail
		}
		position.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		position.toolTip = Strings.menu.goToLine
		position.target = self
		position.action = #selector(goToLine(_:))
		problems.toolTip = Strings.menu.showProblems
		problems.target = self
		problems.action = #selector(showProblems(_:))
		problems.isHidden = true
		restricted.title = Strings.statusBar.restrictedMode
		restricted.image = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: nil)
		restricted.contentTintColor = .systemOrange
		restricted.target = self
		restricted.action = #selector(trustProject(_:))
		restricted.toolTip = Strings.statusBar.restrictedModeHint

		bottomPanel.image = NSImage(systemSymbolName: "rectangle.bottomthird.inset.filled", accessibilityDescription: Strings.panel.bottomPanel)
		bottomPanel.setButtonType(.toggle)
		bottomPanel.isBordered = false
		bottomPanel.controlSize = .small
		bottomPanel.target = self
		bottomPanel.action = #selector(toggleBottomPanel(_:))
		bottomPanel.isHidden = true
		setBottomPanelShown(false)

		branch.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
		branch.target = self
		branch.action = #selector(showBranches(_:))
		branch.isHidden = true
		branch.setContentCompressionResistancePriority(.defaultLow + 1, for: .horizontal)

		languageServer.isBordered = false
		languageServer.controlSize = .small
		languageServer.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		languageServer.imagePosition = .imageLeading
		languageServer.lineBreakMode = .byTruncatingTail
		languageServer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		languageServer.target = self
		languageServer.action = #selector(languageServerClicked(_:))
		languageServer.isHidden = true

		let right = NSStackView(views: [languageServer, readOnly, language, lineEnding, indentation, encoding])
		right.spacing = 10
		right.setHuggingPriority(.required, for: .horizontal)
		// Takes the free width, so the file's format stays at the right edge.
		let space = NSView()
		space.setContentHuggingPriority(.init(1), for: .horizontal)
		space.setContentCompressionResistancePriority(.init(1), for: .horizontal)
		let row = NSStackView(views: [bottomPanel, restricted, branch, problems, position, space, right])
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
			heightAnchor.constraint(equalToConstant: 24),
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
		[restricted.isHidden ? "" : restricted.title, branch.isHidden ? "" : branch.title, position.title,
		 languageServer.isHidden ? "" : languageServer.title, readOnly.isHidden ? "" : readOnly.stringValue, language.stringValue,
		 lineEnding.titleOfSelectedItem ?? lineEnding.itemTitle(at: 0), indentation.itemTitle(at: 0), encoding.itemTitle(at: 0)]
			.filter { !$0.isEmpty }.joined(separator: " | ")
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
		let title = NSMutableAttributedString()
		for (count, severity) in [(errors, EditorDiagnostic.Severity.error), (warnings, .warning)] where count > 0 {
			let color = EditorDiagnostic(range: 0..<0, severity: severity, message: "").color
			let icon = NSTextAttachment()
			icon.image = NSImage(systemSymbolName: HoverController.severitySymbol(severity).0, accessibilityDescription: nil)?
				.withSymbolConfiguration(.init(pointSize: NSFont.smallSystemFontSize, weight: .regular).applying(.init(paletteColors: [color])))
			if title.length > 0 { title.append(NSAttributedString(string: "  ")) }
			title.append(NSAttributedString(attachment: icon))
			title.append(NSAttributedString(string: " \(count)"))
		}
		title.addAttributes([.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.secondaryLabelColor],
		                    range: NSRange(location: 0, length: title.length))
		problems.attributedTitle = title
		problems.setAccessibilityLabel([errors > 0 ? Strings.problems.errorCount(count: errors) : "",
		                                warnings > 0 ? Strings.problems.warningCount(count: warnings) : ""]
			.filter { !$0.isEmpty }.joined(separator: ", "))
	}

	@objc private func goToLine(_ sender: Any?) { owner?.goToLine(sender) }
	@objc private func showProblems(_ sender: Any?) { owner?.showProblems(sender) }
	@objc private func showBranches(_ sender: NSButton) { owner?.showBranches(from: sender) }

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
		let text = Self.position(owner.focusedPane.editor)
		if position.title != text { position.title = text }
	}

	func update() {
		guard let owner else { return }
		let pane = owner.focusedPane, doc = pane.document, format = doc.format
		updatePosition()
		language.stringValue = doc.text.language?.name ?? Strings.format.plainText
		restricted.isHidden = owner.project.map { $0.isTrusted } ?? true
		updateGitHead()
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

	/// Shows the project's checked-out branch (hidden without one).
	func updateGitHead() {
		guard let head = owner?.project?.gitHead else {
			branch.isHidden = true
			return
		}
		// The arrow says it opens a menu. The one of the small text font is hard to see.
		let style = NSMutableParagraphStyle()
		style.lineBreakMode = .byTruncatingTail
		let title = NSMutableAttributedString(string: head.label + "  ", attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)])
		title.append(NSAttributedString(string: "▼", attributes: [.font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)]))
		title.addAttributes([.foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style], range: NSRange(location: 0, length: title.length))
		branch.attributedTitle = title
		branch.isHidden = false
		switch head {
		case .branch(let name):
			branch.toolTip = Strings.statusBar.gitBranch(branch: name)
			branch.setAccessibilityLabel(Strings.statusBar.gitBranch(branch: name))
		case .detached(let hash):
			branch.toolTip = Strings.statusBar.detachedHead(commit: hash)
			branch.setAccessibilityLabel(Strings.statusBar.detachedHead(commit: head.label))
		}
	}

	/// Called by the window whenever the bottom panel is shown or hidden.
	func setBottomPanelShown(_ shown: Bool) {
		bottomPanel.isHidden = owner?.project == nil
		bottomPanel.state = shown ? .on : .off
		bottomPanel.contentTintColor = shown ? .controlAccentColor : .secondaryLabelColor
		bottomPanel.toolTip = shown ? Strings.panel.hideBottomPanel : Strings.panel.showBottomPanel
	}

	/// The bottom panel button in window coordinates, nil when hidden (snapshot checks).
	var bottomPanelButtonFrame: NSRect? {
		bottomPanel.isHidden ? nil : bottomPanel.convert(bottomPanel.bounds, to: nil)
	}

	@objc private func toggleBottomPanel(_ sender: Any?) { owner?.toggleBottomPanel(sender) }

	/// Shows gopls when something is worth seeing: work in progress, starting, a crash or a
	/// missing install (which the click offers to install).
	func updateLanguageServer() {
		guard let services = owner?.project?.languageServers else {
			languageServer.isHidden = true
			return
		}
		let status = services.status
		var title: String?, symbol: String?, tint = NSColor.secondaryLabelColor
		switch status {
		case .idle, .locating, .server(.stopped):
			break
		case .missing(let goInstalled):
			title = goInstalled ? Strings.menu.installGopls : Strings.statusBar.goplsNotInstalled
			symbol = "exclamationmark.triangle"
			tint = .systemOrange
		case .installing:
			title = Strings.statusBar.installingGopls
		case .server(.starting), .server(.restarting):
			title = Strings.statusBar.startingGopls
		case .server(.running):
			title = services.progress.text.map { "gopls: " + $0 }
		case .server(.failed):
			title = Strings.statusBar.goplsStopped
			symbol = "exclamationmark.triangle"
			tint = .systemOrange
		}
		languageServer.isHidden = title == nil
		languageServer.title = title ?? ""
		languageServer.image = symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
		languageServer.contentTintColor = tint
		languageServer.toolTip = "gopls — " + LanguageServersPanel.describe(status, progress: services.progress)
	}

	@objc private func languageServerClicked(_ sender: Any?) {
		guard let owner, let services = owner.project?.languageServers else { return }
		if services.status == .missing(goInstalled: true) {
			LanguageServersPanel.confirmInstall(services, in: owner.window)
		} else {
			owner.showLanguageServers()
		}
	}

	@objc private func trustProject(_ sender: Any?) { owner?.toggleProjectTrust(sender) }
}

/// A button with the pointing hand, so it reads as something to click.
private final class PointingButton: NSButton {
	override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
}
