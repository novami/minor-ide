import AppKit
import MinorUI

/// A side or bottom panel with sections switched by a segmented control. Titles that do not fit into the
/// first row go to a second one, and when even that is too short, icons stand for them. Related
/// sections share a segment and are switched above the content. Sections without content show an
/// empty state saying what belongs there (HIG).
@MainActor
final class PanelView: NSView {
	struct Section {
		let title: String
		let symbol: String
		let emptyTitle: String
		let emptyText: String
		/// The index of the section whose segment this one shares.
		var group: Int?
		/// The title of a shared segment, and of the section in the switch above the content.
		var tabTitle: String?
		var switchTitle: String?
		/// false for a section without a segment, opened from a menu or the status bar.
		var inPicker = true
	}

	let sections: [Section]
	/// The section of every segment.
	private let tabs: [Int]
	/// The rows of the picker, the second one empty while everything fits into the first.
	private let rows = [NSSegmentedControl(), NSSegmentedControl()]
	/// The section of a shared segment shown last, by the segment's section.
	private var lastOfGroup: [Int: Int] = [:]
	private(set) var selected = 0
	private let body = NSView()
	private let defaultsKey: String
	/// Views of sections that have content (the rest show their empty state).
	private var contents: [Int: () -> NSView] = [:]
	/// The sections of the segments in each row, with titles or only icons.
	private struct Arrangement: Equatable {
		var parts: [[Int]]
		var titled = true
	}
	private var arrangement: Arrangement
	/// The width with titles of the first so many segments, and of the rest after them.
	private var titledWidths: [(first: CGFloat, rest: CGFloat)] = []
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

	/// `leading` puts the section picker at the leading edge instead of the middle.
	init(sections: [Section], label: String, defaultsKey: String, leading: Bool = false) {
		self.sections = sections
		self.defaultsKey = defaultsKey
		tabs = sections.indices.filter { sections[$0].inPicker && sections[$0].group == nil }
		arrangement = Arrangement(parts: [tabs, []])
		super.init(frame: .zero)
		for row in rows {
			row.trackingMode = .selectOne
			row.segmentStyle = .automatic
			row.controlSize = .regular
			// The titles must not set the narrowest width of the window, or the side panels are pushed out of it.
			row.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
			row.target = self
			row.action = #selector(picked(_:))
			row.setAccessibilityLabel(label)
		}
		arrange(arrangement)
		body.translatesAutoresizingMaskIntoConstraints = false
		addSubview(body)
		NSLayoutConstraint.activate([
			body.leadingAnchor.constraint(equalTo: leadingAnchor),
			body.trailingAnchor.constraint(equalTo: trailingAnchor),
			body.bottomAnchor.constraint(equalTo: bottomAnchor),
		])
		addHeader(leading: leading)
		setAccessibilityRole(.group)
		setAccessibilityLabel(label)
		let saved = UserDefaults.standard.integer(forKey: defaultsKey)
		select(sections.indices.contains(saved) ? saved : 0)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	/// The section picker above the content.
	private func addHeader(leading: Bool) {
		let separator = NSBox()
		separator.boxType = .separator
		let picker = NSStackView(views: rows)
		picker.orientation = .vertical
		picker.alignment = leading ? .leading : .centerX
		picker.spacing = 4
		picker.setHuggingPriority(.required, for: .vertical)
		// Weaker than the rows, or it takes the width of the shorter one and squeezes the other.
		picker.setHuggingPriority(.defaultLow - 2, for: .horizontal)
		picker.setClippingResistancePriority(.defaultLow - 1, for: .horizontal)
		for v in [picker, separator] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			addSubview(v)
		}
		NSLayoutConstraint.activate([
			picker.topAnchor.constraint(equalTo: topAnchor, constant: 6),
			picker.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
			leading ? picker.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8)
				: picker.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
			separator.topAnchor.constraint(equalTo: picker.bottomAnchor, constant: 6),
			separator.leadingAnchor.constraint(equalTo: leadingAnchor),
			separator.trailingAnchor.constraint(equalTo: trailingAnchor),
			body.topAnchor.constraint(equalTo: separator.bottomAnchor),
		])
		if !leading { picker.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true }
	}

	override func layout() {
		if bounds.width > 0 {
			let fitting = arrangement(in: bounds.width - 16) // the margins
			if fitting != arrangement { arrange(fitting) }
		}
		super.layout()
	}

	/// The first row takes all it has room for.
	private func arrangement(in room: CGFloat) -> Arrangement {
		if titledWidths.isEmpty {
			titledWidths = (0...tabs.count).map { (width(of: tabs.prefix($0)), width(of: tabs.dropFirst($0))) }
		}
		guard let count = titledWidths.lastIndex(where: { $0.first <= room }), titledWidths[count].rest <= room else {
			return Arrangement(parts: [tabs, []], titled: false)
		}
		return Arrangement(parts: [Array(tabs.prefix(count)), Array(tabs.dropFirst(count))])
	}

	private func width(of tabs: ArraySlice<Int>) -> CGFloat {
		guard !tabs.isEmpty else { return 0 }
		let control = NSSegmentedControl()
		fill(control, with: Array(tabs), titled: true)
		return control.intrinsicContentSize.width
	}

	private func fill(_ control: NSSegmentedControl, with indices: [Int], titled: Bool) {
		control.segmentCount = indices.count
		for (i, index) in indices.enumerated() {
			let section = sections[index], title = section.tabTitle ?? section.title
			control.setLabel(titled ? title : "", forSegment: i)
			control.setToolTip(titled ? nil : title, forSegment: i)
			control.setImage(NSImage(systemSymbolName: section.symbol, accessibilityDescription: title)?
				.withSymbolConfiguration(.init(pointSize: 14, weight: .regular)), forSegment: i)
			control.setImageScaling(.scaleProportionallyDown, forSegment: i)
		}
	}

	private func arrange(_ new: Arrangement) {
		arrangement = new
		for (row, part) in zip(rows, new.parts) {
			fill(row, with: part, titled: new.titled)
			row.isHidden = part.isEmpty
		}
		markSelected()
	}

	/// The segment of the shown section, none for a section without one.
	private func markSelected() {
		let tab = sections.indices.contains(selected) ? sections[selected].group ?? selected : -1
		for (row, part) in zip(rows, arrangement.parts) { row.selectedSegment = part.firstIndex(of: tab) ?? -1 }
	}

	func select(_ index: Int) {
		selected = index
		let tab = sections[index].group ?? index
		lastOfGroup[tab] = index
		markSelected()
		body.subviews.forEach { $0.removeFromSuperview() }
		var top = body.topAnchor
		if let switcher = switcher(for: tab) {
			switcher.translatesAutoresizingMaskIntoConstraints = false
			body.addSubview(switcher)
			NSLayoutConstraint.activate([
				switcher.topAnchor.constraint(equalTo: body.topAnchor, constant: 6),
				switcher.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 8),
			])
			top = switcher.bottomAnchor
			// The controls of the section share the row of the switch, the content gets the height of a row more.
			if let bar = (contents[index]?() as? PanelContentView)?.bar {
				bar.translatesAutoresizingMaskIntoConstraints = false
				body.addSubview(bar)
				NSLayoutConstraint.activate([
					bar.centerYAnchor.constraint(equalTo: switcher.centerYAnchor),
					bar.leadingAnchor.constraint(equalTo: switcher.trailingAnchor, constant: 12),
					bar.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor, constant: -8),
				])
			}
		}
		if let content = contents[index]?() {
			content.translatesAutoresizingMaskIntoConstraints = false
			body.addSubview(content)
			NSLayoutConstraint.activate([
				content.topAnchor.constraint(equalTo: top),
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

	/// The switch between the sections of a shared segment, nil for a segment of one section.
	private func switcher(for tab: Int) -> NSSegmentedControl? {
		let members = sections.indices.filter { $0 == tab || sections[$0].group == tab }
		guard members.count > 1 else { return nil }
		let control = NSSegmentedControl(labels: members.map { sections[$0].switchTitle ?? sections[$0].title },
		                                 trackingMode: .selectOne, target: self, action: #selector(switched(_:)))
		control.controlSize = .small
		control.selectedSegment = members.firstIndex(of: selected) ?? 0
		for (i, index) in members.enumerated() { control.setTag(index, forSegment: i) }
		return control
	}

	/// Shows the view `content` returns as the section's content. It is asked for only while
	/// the section is selected, so a section never opened costs nothing. Call again when
	/// the project made another view.
	func setContent(at index: Int, _ content: @escaping () -> NSView) {
		contents[index] = content
		if selected == index, content().superview !== body { select(index) }
	}

	/// After the user clicked a section.
	var onPick: ((Int) -> Void)?

	@objc private func picked(_ sender: NSSegmentedControl) {
		let part = arrangement.parts[sender === rows[1] ? 1 : 0]
		guard part.indices.contains(sender.selectedSegment) else { return }
		let tab = part[sender.selectedSegment]
		show(lastOfGroup[tab] ?? tab)
	}

	@objc private func switched(_ sender: NSSegmentedControl) { show(sender.tag(forSegment: sender.selectedSegment)) }

	/// A click of the user.
	private func show(_ index: Int) {
		select(index)
		onPick?(index)
	}

#if DEBUG
	/// Snapshot mode: a click on the segment of a section.
	func click(_ index: Int) {
		for (row, part) in zip(rows, arrangement.parts) {
			guard let segment = part.firstIndex(of: index) else { continue }
			row.selectedSegment = segment
			row.sendAction(row.action, to: row.target)
		}
	}
#endif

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
	static func inspector() -> PanelView {
		let panel = PanelView(sections: rightSections, label: Strings.panel.rightPanel, defaultsKey: "InspectorSection", leading: true)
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
			        emptyText: Strings.panel.languageServersEmpty, inPicker: false),
			Section(title: Strings.panel.outline, symbol: "list.bullet.indent",
			        emptyTitle: Strings.panel.noOutline,
			        emptyText: Strings.panel.outlineEmpty),
			Section(title: Strings.panel.bookmarks, symbol: "bookmark",
			        emptyTitle: Strings.panel.noBookmarks,
			        emptyText: Strings.panel.bookmarksEmpty),
			Section(title: Strings.panel.hierarchy, symbol: "point.3.connected.trianglepath.dotted",
			        emptyTitle: Strings.panel.noHierarchy,
			        emptyText: Strings.panel.hierarchyEmpty, tabTitle: Strings.panel.hierarchyTab),
			Section(title: Strings.panel.xdebug, symbol: "ladybug",
			        emptyTitle: Strings.panel.noXdebug,
			        emptyText: Strings.panel.xdebugEmpty, group: debugSection),
			Section(title: Strings.panel.callHierarchy, symbol: "arrow.left.arrow.right",
			        emptyTitle: Strings.panel.noCallHierarchy,
			        emptyText: Strings.panel.callHierarchyEmpty, group: hierarchySection),
		]
	}

	static func bottom() -> PanelView {
		PanelView(sections: bottomSections, label: Strings.panel.bottomPanel, defaultsKey: "BottomPanelSection", leading: true)
	}
}

/// Tells a panel when it comes on screen and leaves it.
final class PanelContentView: NSView {
	var onShow: (() -> Void)?
	var onHide: (() -> Void)?
	/// After another width was set.
	var onWidth: ((CGFloat) -> Void)?
	/// The controls of a section that shares its segment with another, they stand next to the switch between them.
	var bar: NSView?

	override func setFrameSize(_ size: NSSize) {
		let old = frame.width
		super.setFrameSize(size)
		if size.width != old { onWidth?(size.width) }
	}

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
