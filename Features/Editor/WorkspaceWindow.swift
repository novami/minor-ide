import AppKit
import MinorUI

/// The window of a project, or of files outside projects: the toolbar, the project tree, the bottom
/// and right panel and the status bar, all shared by its tabs. Another tab changes only the editor.
/// The tab in front is the window's delegate, so the menu commands go to it.
@MainActor
final class WorkspaceWindow: NSObject {
	let window: EditorWindow
	/// nil for files outside projects.
	let project: Project?
	private(set) var tabs: [DocumentWindow] = []
	/// The tab in front, nil only until the first one is added.
	private(set) weak var current: DocumentWindow?

	let sidebar: ProjectSidebar?
	let bottomPanel: PanelView?
	let rightPanel: PanelView?
	/// Split items of a project window: sidebar, right panel (a trailing sidebar item), bottom panel.
	private(set) var panels: Panels?
	private(set) var panelSplitViews: [NSSplitView] = []
	private(set) weak var projectSplit: ProjectSplitController?
	var animatingPanels = 0

	/// The tabs, the update and trust banners, the tab in front and the status bar.
	let content: NSStackView
	private let editorPlace = NSView()
	let tabStrip = FileTabStrip()
	/// Cursor position, language and the file's format under the editor.
	let statusBar = StatusBar()

	// The toolbar, see WindowToolbar.swift.
	/// The project's name.
	let titleLabel = NSTextField(labelWithString: "")
	lazy var titleWidth = titleLabel.widthAnchor.constraint(equalToConstant: 0)
	/// The branch.
	let branchButton = NSButton()
	var rightPanelButton: NSButton?
	var sidebarButton: NSButton?
	/// Holds the sidebar button at the sidebar's edge.
	let sidebarSpace = NSView()
	lazy var sidebarSpaceWidth = sidebarSpace.widthAnchor.constraint(equalToConstant: 1)

	/// Position and size: one per project, one for loose files.
	private let frameKeeper: WindowFrameKeeper
	private var placed = false

	/// Bar in the window of a project that is not trusted. Hiding it lasts as long as the window.
	private let trustBanner = DiskBanner(symbol: "shield.lefthalf.filled", tint: .secondaryLabelColor, returnKey: false)
	private var trustBannerDismissed = false
	/// The offer of a newer version, see WindowUpdate.swift.
	let updateButton = NSButton()
	let updateBanner = DiskBanner(symbol: "arrow.down.circle.fill", tint: .systemOrange, returnKey: false)

	init(project: Project?) {
		self.project = project
		window = EditorWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
		                      styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.tabbingMode = .disallowed // the tabs are the window's own
		frameKeeper = WindowFrameKeeper(window, name: project.map { "project:" + $0.url.path } ?? "file")
		sidebar = project.map(ProjectSidebar.init)
		bottomPanel = project == nil ? nil : .bottom()
		rightPanel = project == nil ? nil : .inspector()
		trustBanner.setContentHuggingPriority(.required, for: .vertical)
		updateBanner.setContentHuggingPriority(.required, for: .vertical)
		editorPlace.setContentHuggingPriority(.defaultLow, for: .vertical)
		content = NSStackView(views: [tabStrip, updateBanner, trustBanner, editorPlace, statusBar])
		content.orientation = .vertical
		content.spacing = 0
		content.alignment = .width
		content.distribution = .fill
		super.init()
		for view in [tabStrip, editorPlace, statusBar] { view.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true }
		if let sidebar, let bottomPanel, let rightPanel {
			buildPanels(sidebar, bottomPanel, rightPanel)
		} else {
			window.contentView = content
		}
		tabStrip.attach(to: self)
		installToolbar()
		window.closesTab = { [weak self] in self?.closePaneOrTab() ?? false }
		observePanels()
		attachPanels()
		observeProject()
		updateTrustBanner()
		observeUpdate()
	}

	private static let bottomPanelName = "ProjectBottomPanel"
	/// The bottom panel until the user gives it another height: a few rows of every section.
	private static let bottomPanelHeight: CGFloat = 270
	var bottomHeight: CGFloat { bottomPanel?.frame.height ?? 0 }

	/// Sidebar, editor over the bottom panel, right panel, in split view controllers.
	private func buildPanels(_ sidebar: ProjectSidebar, _ bottomPanel: PanelView, _ rightPanel: PanelView) {
		func controller(_ view: NSView) -> NSViewController {
			let controller = NSViewController()
			controller.view = view
			return controller
		}
		let split = ProjectSplitController()
		projectSplit = split
		split.splitView = VisibleDividerSplitView(hidesLastDivider: true)
		split.splitView.isVertical = true // a custom split view defaults to stacked panes
		split.splitView.dividerStyle = .thin
		let sideItem = NSSplitViewItem(sidebarWithViewController: controller(sidebar))
		sideItem.minimumThickness = 180
		sideItem.canCollapse = true
		let center = NSSplitViewController()
		center.splitView = VisibleDividerSplitView()
		center.splitView.isVertical = false
		center.splitView.dividerStyle = .thin
		let editorItem = NSSplitViewItem(viewController: controller(content))
		editorItem.minimumThickness = 120
		center.addSplitViewItem(editorItem)
		let bottomItem = NSSplitViewItem(viewController: controller(bottomPanel))
		bottomItem.canCollapse = true
		bottomItem.minimumThickness = 100
		bottomItem.holdingPriority = .defaultLow + 10 // the editor takes window resizes
		center.addSplitViewItem(bottomItem)
		let isFirst = UserDefaults.standard.object(forKey: "NSSplitView Subview Frames " + Self.bottomPanelName) == nil
		center.splitView.autosaveName = Self.bottomPanelName
		// A sidebar item like the left one (same material). An inspector item keeps the height of
		// a tab bar free above itself twice.
		let inspectorItem = NSSplitViewItem(sidebarWithViewController: controller(rightPanel))
		inspectorItem.holdingPriority = .defaultLow + 10
		inspectorItem.minimumThickness = 240
		inspectorItem.canCollapse = true
		split.addSplitViewItem(sideItem)
		split.addSplitViewItem(NSSplitViewItem(viewController: center))
		split.addSplitViewItem(inspectorItem)
		split.splitView.autosaveName = "ProjectLayout" // new key: 0.4.6 and 0.4.7 saved stacked frames under the old one
		panels = Panels(side: sideItem, inspector: inspectorItem, bottom: bottomItem)
		panelSplitViews = [split.splitView, center.splitView]
		window.contentViewController = split
		// The title is a toolbar item of its own width. The system's title keeps a wide
		// minimum, which leaves a gap between a short name and the buttons next to it.
		window.titleVisibility = .hidden
		window.setContentSize(NSSize(width: 1300, height: 800))
		if isFirst {
			window.layoutIfNeeded()
			center.splitView.setPosition(center.splitView.frame.height - Self.bottomPanelHeight, ofDividerAt: 0)
		}
		split.onToggleSidebar = { [weak self] in self?.toggle(\.side) }
		sidebar.onOpen = { url in (NSApp.delegate as? AppDelegate)?.open(url) }
		sidebar.onShowHistory = { [weak self] url in
			(NSApp.delegate as? AppDelegate)?.open(url)
			guard let tab = self?.current, tab.document.url?.stablePath == url.stablePath else { return }
			tab.showLocalHistory(nil)
		}
		sidebar.onOpenInSplit = { [weak self] url in
			guard let tab = self?.current else { return }
			(NSApp.delegate as? AppDelegate)?.open(url, inSplitOf: tab)
		}
		bottomPanel.onPick = { [weak self] section in
			if section == PanelView.terminalSection { self?.focusTerminal() }
		}
	}

	private func observeProject() {
		guard let project else { return }
		project.onTrustChange.append { [weak self] in
			self?.updateTrustBanner()
			self?.statusBar.update()
			self?.updateBranchButton()
		}
		project.onGitHeadChange.append { [weak self] in
			self?.updateBranchButton()
			self?.window.toolbar?.validateVisibleItems()
		}
		project.onSyncChange.append { [weak self] in self?.updateSyncBadges() }
		project.refreshSyncCounts()
		updateSyncBadges()
		project.testResults.onOutcomeChange.append { [weak self] in self?.updateTestsButton() }
		for services in project.languageServers.all { services.onUpdate.append { [weak self] in self?.statusBar.updateLanguageServer() } }
		project.runWatch.onChange.append { [weak self] in self?.statusBar.updateRuns() }
		project.problems.onCounts.append { [weak self] in self?.statusBar.setProblems(errors: $0, warnings: $1) }
		statusBar.setProblems(errors: project.problems.counts.errors, warnings: project.problems.counts.warnings)
	}

	// MARK: Showing

	/// Brings the window to front. The first time where it was last (`restoring`), otherwise
	/// centred or cascaded from `after` like new document windows in standard Mac apps.
	func show(after previous: NSWindow? = nil, restoring: Bool = false) {
		if !placed {
			if restoring, frameKeeper.restore() {
				// where it was last
			} else if let previous {
				window.setFrameTopLeftPoint(previous.cascadeTopLeft(from: NSPoint(x: previous.frame.minX, y: previous.frame.maxY)))
			} else {
				window.center()
			}
			placed = true
		}
		window.makeKeyAndOrderFront(nil)
		frameKeeper.finishRestore()
	}

	func becameKey() {
		applyPanels()
		attachPanels()
		project?.refreshGitHead()
		project?.refreshSyncCounts()
		project?.madeGit?.filesChanged() // a commit or checkout while away
		updateBranchButton()
	}

	/// Title, file and dot of unsaved changes after a change of a tab.
	func updateTitle() {
		if let current {
			window.title = current.windowTitle
			window.representedURL = current.url
			titleLabel.stringValue = project?.name ?? current.tabTitle
			titleLabel.toolTip = project?.url.path ?? current.url?.path
			updateTitleWidth()
			statusBar.update()
		}
		// The dot in the close button, which closes all tabs.
		let edited = tabs.contains(where: \.isEdited)
		if window.isDocumentEdited != edited { window.isDocumentEdited = edited }
		NotificationCenter.default.post(name: .fileTabsDidChange, object: nil)
	}

	// MARK: Tabs

	/// Adds a tab after the one in front. The first one is shown at once.
	func add(_ tab: DocumentWindow) {
		let index = tabs.firstIndex { $0 === current }.map { $0 + 1 } ?? tabs.count
		tabs.insert(tab, at: index)
		if current == nil { select(tab) }
	}

	/// Puts the editor of `tab` into the window. Everything around it stays.
	func select(_ tab: DocumentWindow) {
		guard current !== tab, tabs.contains(where: { $0 === tab }) else { return }
		let previous = current
		previous?.willLeave()
		current = tab
		tab.view.frame = editorPlace.bounds
		tab.view.translatesAutoresizingMaskIntoConstraints = false
		editorPlace.addSubview(tab.view)
		NSLayoutConstraint.activate([
			tab.view.topAnchor.constraint(equalTo: editorPlace.topAnchor),
			tab.view.bottomAnchor.constraint(equalTo: editorPlace.bottomAnchor),
			tab.view.leadingAnchor.constraint(equalTo: editorPlace.leadingAnchor),
			tab.view.trailingAnchor.constraint(equalTo: editorPlace.trailingAnchor),
		])
		window.delegate = tab
		statusBar.owner = tab
		aimToolbar(at: tab)
		window.makeFirstResponder(tab.find.editor)
		previous?.view.removeFromSuperview() // after the focus left it
		tab.didEnter()
		updatePanelButtons()
		statusBar.updateLanguageServer()
		statusBar.updateRuns()
		window.toolbar?.validateVisibleItems()
		guard window.isVisible else { return }
		// Complete from its first frame.
		window.layoutIfNeeded()
		tab.panes.forEach { $0.editor.updateSize() }
	}

	/// Moves a tab to another place among the tabs.
	func move(_ tab: DocumentWindow, to index: Int) {
		guard let from = tabs.firstIndex(where: { $0 === tab }), tabs.indices.contains(index) else { return }
		tabs.insert(tabs.remove(at: from), at: index)
		NotificationCenter.default.post(name: .fileTabsDidChange, object: nil)
	}

	/// `documents` window by window, each in the order of its tabs.
	static func inTabOrder(_ documents: [DocumentWindow]) -> [DocumentWindow] {
		var seen = Set<ObjectIdentifier>()
		return documents.filter { seen.insert(ObjectIdentifier($0.shell)).inserted }.flatMap(\.shell.tabs)
	}

	/// The tab `offset` places further, around the ends.
	func selectTab(movedBy offset: Int) {
		guard window.attachedSheet == nil, tabs.count > 1, let index = tabs.firstIndex(where: { $0 === current }) else { return }
		select(tabs[(index + offset + tabs.count) % tabs.count])
	}

	/// Closes tabs one by one. One with unsaved changes comes to the front and asks, Cancel stops.
	func close(_ closing: [DocumentWindow]) {
		guard window.attachedSheet == nil else { return }
		closeNext(closing[...])
	}

	private func closeNext(_ remaining: ArraySlice<DocumentWindow>) {
		guard let tab = remaining.first else { return }
		guard tab.asksBeforeClosing else {
			remove(tab)
			return closeNext(remaining.dropFirst())
		}
		select(tab)
		window.makeKeyAndOrderFront(nil)
		tab.confirmClose { [weak self] ok in
			guard ok else { return }
			self?.remove(tab)
			// The next question waits for the sheet of this one to go.
			DispatchQueue.main.async { self?.closeNext(remaining.dropFirst()) }
		}
	}

	/// Takes the tab out without asking. The window closes with the last one.
	func remove(_ tab: DocumentWindow) {
		guard let index = tabs.firstIndex(where: { $0 === tab }) else { return }
		guard tabs.count > 1 else { return window.close() }
		if tab === current { select(tabs[index + 1 < tabs.count ? index + 1 : index - 1]) }
		tabs.remove(at: index)
		tab.closed()
		updateTitle()
	}

	/// File › Close (⌘W): the focused pane of a split, else the tab. false leaves it to the window.
	private func closePaneOrTab() -> Bool {
		guard let current else { return false }
		if current.closeFocusedPane() { return true }
		guard tabs.count > 1 else { return false }
		close([current])
		return true
	}

	/// The files that ask before the whole window closes, each with a tab that shows it. A file in two
	/// tabs of this window is in no other one, so it asks too, once.
	var unsavedFiles: [(tab: DocumentWindow, file: FileDocument)] {
		let editors = tabs.flatMap { $0.panes.map(\.editor) }
		return tabs.reduce(into: []) { found, tab in
			for file in tab.documents where tab.needsConfirm(file, closing: editors) && !found.contains(where: { $0.file === file }) {
				found.append((tab, file))
			}
		}
	}

	/// The close button of the window: every file with unsaved changes asks first.
	func shouldClose() -> Bool {
		let unsaved = unsavedFiles
		guard !unsaved.isEmpty else { return true }
		func ask(_ remaining: ArraySlice<(tab: DocumentWindow, file: FileDocument)>) {
			guard let next = remaining.first else { return window.close() }
			// Saved meanwhile, as when its tab was left.
			guard unsavedFiles.contains(where: { $0.file === next.file }) else { return ask(remaining.dropFirst()) }
			next.tab.confirmSave(next.file) { ok in
				if ok { DispatchQueue.main.async { ask(remaining.dropFirst()) } }
			}
		}
		ask(unsaved[...])
		return false
	}

	/// The tab in front goes last, the project opens with it again.
	func willClose() {
		let closing = tabs.filter { $0 !== current } + [current].compactMap(\.self)
		tabs = []
		closing.forEach { $0.closed() }
	}

	// MARK: Restricted Mode (D18)

	private func updateTrustBanner() {
		guard let project, !project.isTrusted, !trustBannerDismissed else {
			trustBanner.isHidden = true
			return
		}
		trustBanner.show(Strings.window.restrictedModeBanner, [
			(Strings.menu.trustProject, { [weak self] in self?.current?.toggleProjectTrust(nil) }, false),
			(Strings.window.learnMore, { DocumentWindow.openHelp(anchor: "restricted-mode") }, false),
			(Strings.window.hide, { [weak self] in self?.trustBannerDismissed = true }, true),
		])
	}
}

// MARK: Panels

extension WorkspaceWindow {
	struct Panels {
		let side, inspector, bottom: NSSplitViewItem
	}

	/// Which panels are hidden is shared by all project windows.
	static let panelKeys = (side: "PanelSidebarHidden", inspector: "PanelInspectorHidden", bottom: "PanelBottomHidden")

	private func observePanels() {
		guard panels != nil else { return }
		applyPanels()
		// Split views post this after collapsing or expanding an item.
		for view in panelSplitViews {
			NotificationCenter.default.addObserver(self, selector: #selector(panelsResized(_:)),
			                                       name: NSSplitView.didResizeSubviewsNotification, object: view)
		}
	}

	/// The toolbar buttons of the side panels and the bottom panel's status bar button follow the panels.
	func updatePanelButtons(sideShown: Bool? = nil, rightShown: Bool? = nil, bottomShown: Bool? = nil) {
		guard let panels else { return }
		let side = sideShown ?? !panels.side.isCollapsed
		Self.describe(sidebarButton, side ? Strings.panel.hideSidebar : Strings.menu.showSidebar)
		let right = rightShown ?? !panels.inspector.isCollapsed
		Self.describe(rightPanelButton, right ? Strings.panel.hideRightPanel : Strings.panel.showRightPanel)
		statusBar.setBottomPanelShown(bottomShown ?? !panels.bottom.isCollapsed)
	}

	@objc private func panelsResized(_ notification: Notification) {
		updateSidebarSpace()
		if animatingPanels == 0 {
			updatePanelButtons()
			updateBranchButton()
		}
		guard let panels, window.isKeyWindow else { return }
		let d = UserDefaults.standard
		// Every step of a dragged divider comes here.
		for (item, key) in [(panels.side, Self.panelKeys.side), (panels.inspector, Self.panelKeys.inspector), (panels.bottom, Self.panelKeys.bottom)]
			where d.bool(forKey: key) != item.isCollapsed {
			d.set(item.isCollapsed, forKey: key)
		}
	}

	/// Between the side panels.
	var editorWidth: CGFloat { panelSplitViews.first?.arrangedSubviews.dropFirst().first?.frame.width ?? 0 }
	var isSidebarCollapsed: Bool { panels?.side.isCollapsed ?? false }

	private func applyPanels() {
		guard let panels else { return }
		let d = UserDefaults.standard
		for (item, key) in [(panels.side, Self.panelKeys.side), (panels.inspector, Self.panelKeys.inspector), (panels.bottom, Self.panelKeys.bottom)] {
			let hidden = d.bool(forKey: key)
			if item.isCollapsed != hidden { item.isCollapsed = hidden }
		}
		updatePanelButtons()
	}

	/// What the sections show. A section never opened builds nothing.
	private func attachPanels() {
		guard let project, let bottomPanel, let rightPanel else { return }
		bottomPanel.setContent(at: PanelView.terminalSection) { project.terminal.view }
		bottomPanel.setContent(at: PanelView.searchSection) { project.findInFiles.view }
		bottomPanel.setContent(at: PanelView.usagesSection) { project.usages.view }
		bottomPanel.setContent(at: PanelView.problemsSection) { project.problems.view }
		bottomPanel.setContent(at: PanelView.testsSection) { project.testResults.view }
		bottomPanel.setContent(at: PanelView.debugSection) { project.debugPanel.view }
		bottomPanel.setContent(at: PanelView.gitSection) { project.git.view }
		bottomPanel.setContent(at: PanelView.dockerSection) { project.docker.view }
		bottomPanel.setContent(at: PanelView.querySection) { project.query.view }
		bottomPanel.setContent(at: PanelView.languageServersSection) { project.languageServersPanel.view }
		bottomPanel.setContent(at: PanelView.outlineSection) { project.outline.view }
		bottomPanel.setContent(at: PanelView.bookmarksSection) { project.bookmarks.view }
		bottomPanel.setContent(at: PanelView.hierarchySection) { project.hierarchy.view }
		bottomPanel.setContent(at: PanelView.xdebugSection) { project.xdebug.view }
		bottomPanel.setContent(at: PanelView.callsSection) { project.calls.view }
		rightPanel.setContent(at: 0) { project.databaseBrowser.view }
		rightPanel.setContent(at: 1) { project.serverBrowser.view }
	}

	/// Selects a section of the bottom panel and slides the panel in. nil in a window without a project.
	@discardableResult
	func show(section: Int) -> Project? {
		guard let project, let bottomPanel, let item = panels?.bottom else { return nil }
		attachPanels()
		bottomPanel.select(section)
		if item.isCollapsed { toggle(\.bottom) }
		return project
	}

	func show(rightSection section: Int) {
		guard let rightPanel, let item = panels?.inspector else { return }
		attachPanels()
		rightPanel.select(section)
		if item.isCollapsed { toggle(\.inspector) }
	}

	func toggleBottomPanel() {
		guard let project, let item = panels?.bottom else { return }
		let showing = item.isCollapsed
		if !showing, let terminal = project.madeTerminal, let responder = window.firstResponder as? NSView,
		   responder.isDescendant(of: terminal.view) {
			focusEditor() // the focus doesn't stay in a hidden panel
		}
		toggle(\.bottom)
		if showing { focusBottomSection() } // still collapsed while it slides in
	}

	private func focusEditor() { window.makeFirstResponder(current?.find.editor) }

	/// The keyboard focus goes into the shown section, where it has something to type into or choose from.
	func focusBottomSection() {
		switch bottomPanel?.selected {
		case PanelView.searchSection: project?.findInFiles.focus(query: nil)
		case PanelView.languageServersSection, PanelView.usagesSection, PanelView.problemsSection,
		     PanelView.testsSection, PanelView.querySection, PanelView.outlineSection, PanelView.hierarchySection, PanelView.xdebugSection,
		     PanelView.callsSection: break
		case PanelView.bookmarksSection: project?.bookmarks.focus()
		case PanelView.debugSection: project?.debugPanel.focus()
		case PanelView.gitSection: project?.git.focus()
		case PanelView.dockerSection: project?.docker.focus()
		default: focusTerminal(evenIfCollapsed: true)
		}
		// The section before went away with the focus, and this one has nothing for it.
		if window.firstResponder === window { focusEditor() }
	}

	func focusTerminal(evenIfCollapsed: Bool = false) {
		guard let project, let bottom = panels?.bottom, evenIfCollapsed || !bottom.isCollapsed else { return }
		attachPanels()
		project.terminal.focus()
	}

	/// Panels slide in and out unless Reduce Motion is on.
	func toggle(_ panel: KeyPath<Panels, NSSplitViewItem>) {
		guard let panels else { return }
		let item = panels[keyPath: panel]
		let collapse = !item.isCollapsed
		if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
			item.isCollapsed = collapse
		} else {
			// Resizes during the slide still report the old state. The buttons ignore them.
			animatingPanels += 1
			NSAnimationContext.runAnimationGroup { _ in
				item.animator().isCollapsed = collapse
			} completionHandler: { [weak self] in
				MainActor.assumeIsolated {
					self?.animatingPanels -= 1
					self?.updatePanelButtons()
					self?.updateSidebarSpace()
					self?.updateBranchButton()
				}
			}
		}
		// The buttons switch at once, not after the animation.
		updatePanelButtons(sideShown: item === panels.side ? !collapse : nil,
		                   rightShown: item === panels.inspector ? !collapse : nil,
		                   bottomShown: item === panels.bottom ? !collapse : nil)
	}
}

/// Lets the window slide the sidebar like its other panels, whichever way the command comes.
final class ProjectSplitController: NSSplitViewController {
	var onToggleSidebar: (() -> Void)?

	override func toggleSidebar(_ sender: Any?) { onToggleSidebar?() }
}

/// A split view whose dividers are easier to see than the system's faint line.
final class VisibleDividerSplitView: NSSplitView {
	/// The line left of the right panel is not drawn, its material already sets it apart.
	private let hidesLastDivider: Bool

	init(hidesLastDivider: Bool = false) {
		self.hidesLastDivider = hidesLastDivider
		super.init(frame: .zero)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	override var dividerColor: NSColor { MinorStyle.divider }

	override func drawDivider(in rect: NSRect) {
		if hidesLastDivider, subviews.count > 2, rect.minX > subviews[1].frame.minX { return }
		super.drawDivider(in: rect)
	}
}
