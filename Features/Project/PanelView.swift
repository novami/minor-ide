import AppKit
import MinorUI

/// A side or bottom panel with sections switched by a segmented control. Sections without
/// content show an empty state saying what belongs there (HIG).
@MainActor
final class PanelView: NSView {
	struct Section {
		let title: String
		let symbol: String
		let emptyTitle: String
		let emptyText: String
	}

	let sections: [Section]
	private let picker: NSSegmentedControl
	private let body = NSView()
	private let defaultsKey: String
	/// Views of sections that have content (the rest show their empty state).
	private var contents: [Int: () -> NSView] = [:]
	/// The width of the picker with its titles, and whether it shows icons only for lack of it.
	private var titledWidth: CGFloat = 0
	private var compact = false
	/// Draws the window background instead of letting the sidebar material show through.
	var solidBackground = false {
		didSet { wantsLayer = solidBackground; needsDisplay = true }
	}

	override var wantsUpdateLayer: Bool { solidBackground }

	override func updateLayer() {
		guard solidBackground else { return }
		effectiveAppearance.performAsCurrentDrawingAppearance {
			layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
		}
	}

	/// `leading` puts the section picker at the leading edge instead of the middle. `hide` is
	/// sent up the responder chain by the Hide button at the trailing edge of the header, nil
	/// for a panel without one.
	init(sections: [Section], label: String, defaultsKey: String, leading: Bool = false,
	     hide: (action: Selector, symbol: String, title: String)?) {
		self.sections = sections
		self.defaultsKey = defaultsKey
		picker = NSSegmentedControl(labels: sections.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
		super.init(frame: .zero)
		for (i, s) in sections.enumerated() {
			picker.setImage(NSImage(systemSymbolName: s.symbol, accessibilityDescription: s.title)?
				.withSymbolConfiguration(.init(pointSize: 14, weight: .regular)), forSegment: i)
			picker.setImageScaling(.scaleProportionallyDown, forSegment: i)
		}
		picker.segmentStyle = .automatic
		picker.controlSize = .regular
		// The titles must not set the narrowest width of the window, or the side panels are pushed out of it.
		picker.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
		picker.target = self
		picker.action = #selector(picked(_:))
		picker.setAccessibilityLabel(label)
		body.translatesAutoresizingMaskIntoConstraints = false
		addSubview(body)
		NSLayoutConstraint.activate([
			body.leadingAnchor.constraint(equalTo: leadingAnchor),
			body.trailingAnchor.constraint(equalTo: trailingAnchor),
			body.bottomAnchor.constraint(equalTo: bottomAnchor),
		])
		addHeader(hide: hide, leading: leading)
		setAccessibilityRole(.group)
		setAccessibilityLabel(label)
		let saved = UserDefaults.standard.integer(forKey: defaultsKey)
		select(sections.indices.contains(saved) ? saved : 0)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	/// The section picker, and the Hide button if the panel has one, above the content.
	private func addHeader(hide: (action: Selector, symbol: String, title: String)?, leading: Bool) {
		let separator = NSBox()
		separator.boxType = .separator
		for v in [picker, separator] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			addSubview(v)
		}
		NSLayoutConstraint.activate([
			picker.topAnchor.constraint(equalTo: topAnchor, constant: 6),
			leading ? picker.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
				: picker.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
			separator.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 6),
			separator.leadingAnchor.constraint(equalTo: leadingAnchor),
			separator.trailingAnchor.constraint(equalTo: trailingAnchor),
			body.topAnchor.constraint(equalTo: separator.bottomAnchor),
		])
		if !leading { picker.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true }
		guard let hide else {
			picker.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8).isActive = true
			return
		}
		let hideButton = NSButton(image: NSImage.symbol(hide.symbol, hide.title),
		                          target: nil, action: hide.action)
		hideButton.isBordered = false
		hideButton.controlSize = .small
		hideButton.contentTintColor = .secondaryLabelColor
		hideButton.toolTip = hide.title
		hideButton.translatesAutoresizingMaskIntoConstraints = false
		addSubview(hideButton)
		NSLayoutConstraint.activate([
			hideButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
			hideButton.centerYAnchor.constraint(equalTo: picker.centerYAnchor),
			hideButton.leadingAnchor.constraint(greaterThanOrEqualTo: picker.trailingAnchor, constant: 8),
		])
	}

	override func layout() {
		if titledWidth == 0 { titledWidth = picker.intrinsicContentSize.width }
		// 44 for the margins and the Hide button.
		let narrow = bounds.width > 0 && titledWidth + 44 > bounds.width
		if narrow != compact {
			compact = narrow
			for (i, section) in sections.enumerated() {
				picker.setLabel(narrow ? "" : section.title, forSegment: i)
				picker.setToolTip(narrow ? section.title : nil, forSegment: i)
			}
		}
		super.layout()
	}

	var selected: Int { picker.selectedSegment }

	func select(_ index: Int) {
		picker.selectedSegment = index
		body.subviews.forEach { $0.removeFromSuperview() }
		if let content = contents[index]?() {
			content.translatesAutoresizingMaskIntoConstraints = false
			body.addSubview(content)
			NSLayoutConstraint.activate([
				content.topAnchor.constraint(equalTo: body.topAnchor),
				content.bottomAnchor.constraint(equalTo: body.bottomAnchor),
				content.leadingAnchor.constraint(equalTo: body.leadingAnchor),
				content.trailingAnchor.constraint(equalTo: body.trailingAnchor),
			])
		} else {
			let empty = Self.emptyState(title: sections[index].emptyTitle, text: sections[index].emptyText,
			                           symbol: sections[index].symbol)
			empty.translatesAutoresizingMaskIntoConstraints = false
			body.addSubview(empty)
			NSLayoutConstraint.activate([
				empty.centerXAnchor.constraint(equalTo: body.centerXAnchor),
				empty.centerYAnchor.constraint(equalTo: body.centerYAnchor),
				empty.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 16),
			])
		}
		UserDefaults.standard.set(index, forKey: defaultsKey)
	}

	/// Shows the view `content` returns as the section's content. It is asked for only while
	/// the section is selected, so a section never opened costs nothing. A view shared by several
	/// panels (the project's terminal in each tab) moves into this one. Call again when this
	/// panel comes to the front.
	func setContent(at index: Int, _ content: @escaping () -> NSView) {
		contents[index] = content
		if selected == index, content().superview !== body { select(index) }
	}

	/// After the user clicked a section.
	var onPick: ((Int) -> Void)?

	@objc private func picked(_ sender: NSSegmentedControl) {
		select(sender.selectedSegment)
		onPick?(sender.selectedSegment)
	}

	/// An empty state: what belongs here and, optionally, a button that adds it.
	static func emptyState(title titleText: String, text emptyText: String, symbol: String? = nil,
	                       button: NSButton? = nil) -> NSView {
		let title = NSTextField(labelWithString: titleText)
		title.font = .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .semibold)
		title.textColor = .secondaryLabelColor
		let text = NSTextField(wrappingLabelWithString: emptyText)
		text.textColor = .secondaryLabelColor
		text.alignment = .center
		let stack = NSStackView(views: [title, text])
		stack.orientation = .vertical
		stack.alignment = .centerX
		stack.spacing = 4
		if let symbol {
			let icon = NSImageView(image: NSImage.symbol(symbol, nil))
			icon.symbolConfiguration = .init(pointSize: 30, weight: .regular)
			icon.contentTintColor = .tertiaryLabelColor
			stack.insertArrangedSubview(icon, at: 0)
			stack.setCustomSpacing(10, after: icon)
		}
		if let button {
			stack.addArrangedSubview(button)
			stack.setCustomSpacing(12, after: text)
		}
		return stack
	}
}

extension PanelView {
	/// Right panel (a trailing sidebar item): saved databases and server browsers (phases 6 and 6b fill them).
	static func inspector(project: Project) -> PanelView {
		let panel = PanelView(sections: rightSections, label: Strings.panel.rightPanel, defaultsKey: "InspectorSection", leading: true, hide: nil)
		panel.setContent(at: 1) { project.serverBrowser.view }
		panel.solidBackground = true
		return panel
	}

	static var rightSections: [Section] {
		[
			Section(title: Strings.common.database, symbol: "cylinder.split.1x2",
			        emptyTitle: Strings.panel.noDatabases,
			        emptyText: Strings.panel.databasesEmpty),
			Section(title: Strings.panel.server, symbol: "server.rack",
			        emptyTitle: Strings.panel.noServers,
			        emptyText: Strings.panel.serversEmpty),
		]
	}

	/// Bottom panel: the project's terminal, Find in Project, usages, problems, test results, the
	/// debugger, Git
	/// changes, Docker, SQL results and the language servers.
	static let terminalSection = 0, searchSection = 1, usagesSection = 2, problemsSection = 3, testsSection = 4,
	           debugSection = 5, gitSection = 6, dockerSection = 7, querySection = 8,
	           languageServersSection = 9, outlineSection = 10, bookmarksSection = 11, hierarchySection = 12, xdebugSection = 13,
	           callsSection = 14

	/// In the order of the numbers above, for the panel and for View › Panels.
	static var bottomSections: [Section] {
		[
			Section(title: Strings.panel.terminal, symbol: "terminal",
			        emptyTitle: Strings.panel.noTerminal,
			        emptyText: Strings.panel.terminalEmpty),
			Section(title: Strings.panel.search, symbol: "magnifyingglass",
			        emptyTitle: Strings.panel.noSearch,
			        emptyText: Strings.panel.searchEmpty),
			Section(title: Strings.panel.usages, symbol: "arrow.up.left.and.arrow.down.right",
			        emptyTitle: Strings.panel.noUsages,
			        emptyText: Strings.panel.usagesEmpty),
			Section(title: Strings.panel.problems, symbol: "exclamationmark.triangle",
			        emptyTitle: Strings.panel.noProblems,
			        emptyText: Strings.panel.problemsEmpty),
			Section(title: Strings.panel.tests, symbol: "checklist",
			        emptyTitle: Strings.panel.noTestResults,
			        emptyText: Strings.panel.testsEmpty),
			Section(title: Strings.debug.panel, symbol: "ladybug",
			        emptyTitle: Strings.debug.panel,
			        emptyText: Strings.debug.panelEmpty),
			Section(title: "Git", symbol: "arrow.triangle.branch",
			        emptyTitle: Strings.git.noRepositoryTitle,
			        emptyText: Strings.git.panelEmpty),
			Section(title: "Docker", symbol: "shippingbox",
			        emptyTitle: "Docker",
			        emptyText: Strings.docker.panelEmpty),
			Section(title: "SQL", symbol: "cylinder.split.1x2",
			        emptyTitle: "SQL",
			        emptyText: Strings.database.panelEmpty),
			Section(title: Strings.panel.languageServers, symbol: "gearshape.2",
			        emptyTitle: Strings.panel.noLanguageServers,
			        emptyText: Strings.panel.languageServersEmpty),
			Section(title: Strings.panel.outline, symbol: "list.bullet.indent",
			        emptyTitle: Strings.panel.noOutline,
			        emptyText: Strings.panel.outlineEmpty),
			Section(title: Strings.panel.bookmarks, symbol: "bookmark",
			        emptyTitle: Strings.panel.noBookmarks,
			        emptyText: Strings.panel.bookmarksEmpty),
			Section(title: Strings.panel.hierarchy, symbol: "point.3.connected.trianglepath.dotted",
			        emptyTitle: Strings.panel.noHierarchy,
			        emptyText: Strings.panel.hierarchyEmpty),
			Section(title: Strings.panel.xdebug, symbol: "ladybug",
			        emptyTitle: Strings.panel.noXdebug,
			        emptyText: Strings.panel.xdebugEmpty),
			Section(title: Strings.panel.callHierarchy, symbol: "arrow.left.arrow.right",
			        emptyTitle: Strings.panel.noCallHierarchy,
			        emptyText: Strings.panel.callHierarchyEmpty),
		]
	}

	static func bottom() -> PanelView {
		PanelView(sections: bottomSections, label: Strings.panel.bottomPanel, defaultsKey: "BottomPanelSection", leading: true,
		   hide: (#selector(DocumentWindow.toggleBottomPanel(_:)), "chevron.down", Strings.panel.hideBottomPanel))
	}
}

/// Tells a panel when it comes on screen and leaves it.
final class PanelContentView: NSView {
	var onShow: (() -> Void)?
	var onHide: (() -> Void)?

	override func viewDidMoveToWindow() {
		super.viewDidMoveToWindow()
		if window != nil { onShow?() } else { onHide?() }
	}
}

/// A tree of a panel with its own actions for Return and Space.
final class ActionOutline: NSOutlineView {
	var onReturn: (() -> Void)?
	var onSpace: (() -> Void)?

	override func keyDown(with event: NSEvent) {
		switch event.keyCode {
		case 36, 76: onReturn?()
		case 49: onSpace?()
		default: super.keyDown(with: event)
		}
	}
}

/// A table of a panel with its own actions for Return and Space.
final class ActionTable: NSTableView {
	var onReturn: (() -> Void)?
	var onSpace: (() -> Void)?

	override func keyDown(with event: NSEvent) {
		switch event.keyCode {
		case 36, 76: onReturn?()
		case 49: onSpace?()
		default: super.keyDown(with: event)
		}
	}
}
