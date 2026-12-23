import AppKit
import MinorUI
import SwiftUI

/// One editor window (a tab of a project window): one or two panes (split), each showing
/// a file. Title, saving and the Format menu follow the focused pane.
@MainActor
final class DocumentWindow: NSObject, NSWindowDelegate, NSToolbarDelegate, NSMenuItemValidation {
	let window: EditorWindow
	/// Panes in the order of the split view. At least one.
	var panes: [EditorPane]
	let editorSplit = NSSplitView()
	let find: FindController
	/// Built when first shown.
	private var findBar: FindBar?
	var findBarView: FindBar { findBar ?? makeFindBar() }
	var isFindBarShown: Bool { findBar.map { !$0.isHidden } ?? false }
	/// The trust banner, the find bar, the editor and the status bar.
	private let content: NSStackView

	/// The folder this window belongs to. Its windows are tabs of one window group.
	let project: Project?
	private var compareWindow: CompareWindow?
	private(set) var sidebar: ProjectSidebar?
	/// Split items of a project window: sidebar, right panel (a trailing sidebar item), bottom panel.
	private var panels: (side: NSSplitViewItem, inspector: NSSplitViewItem, bottom: NSSplitViewItem)?
	/// The project's name in the toolbar of a project window.
	let titleLabel = NSTextField(labelWithString: "")
	/// The branch in the toolbar of a project window.
	let branchButton = NSButton()
	private var panelSplitViews: [NSSplitView] = []
	private(set) var bottomPanel: PanelView?
	private var rightPanel: PanelView?
	private var rightPanelButton: NSButton?
	private var sidebarButton: NSButton?
	private weak var projectSplit: ProjectSplitController?
	private lazy var titleWidth = titleLabel.widthAnchor.constraint(equalToConstant: 0)
	/// Holds the sidebar button at the sidebar's edge.
	private let sidebarSpace = NSView()
	private lazy var sidebarSpaceWidth = sidebarSpace.widthAnchor.constraint(equalToConstant: 1)
	private var animatingPanels = 0
	/// Position and size: one per project (its tabs share the frame), one for loose files.
	private var frameKeeper: WindowFrameKeeper!

	/// The first pane's editor. `splitEditor` is the second pane's.
	var editor: EditorView { panes[0].editor }
	var splitEditor: EditorView? { panes.count > 1 ? panes[1].editor : nil }
	var focusedPane: EditorPane { panes.first { $0.editor === find.editor } ?? panes[0] }
	/// The file of the focused pane.
	var document: FileDocument { focusedPane.document }
	var url: URL? { document.url }
	var format: FormatSettings { document.format }
	var mixedLineEndings: Bool { document.mixedLineEndings }
	/// Files shown in this window, each once.
	var documents: [FileDocument] {
		panes.reduce(into: []) { list, pane in if !list.contains(where: { $0 === pane.document }) { list.append(pane.document) } }
	}

	func pane(showing url: URL) -> EditorPane? {
		panes.first { $0.document.url?.standardizedFileURL == url.standardizedFileURL }
	}

	convenience init(text: String, project: Project? = nil) {
		self.init(document: FileDocument(text: text), project: project)
	}

	init(document: FileDocument, project: Project? = nil) {
		self.project = project
		window = EditorWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		let first = EditorPane(document: document, font: Self.editorFont)
		panes = [first]
		editorSplit.dividerStyle = .thin
		editorSplit.isVertical = true
		editorSplit.addSubview(first.view)
		find = FindController(editor: first.editor)
		trustBanner.setContentHuggingPriority(.required, for: .vertical)
		content = NSStackView(views: [tabStrip, trustBanner, editorSplit, statusBar])
		content.orientation = .vertical
		content.spacing = 0
		content.alignment = .width
		content.distribution = .fill
		editorSplit.setContentHuggingPriority(.defaultLow, for: .vertical)
		// A split view has no width of its own; .width alignment alone leaves it at zero.
		editorSplit.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
		statusBar.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
		tabStrip.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
		if let project {
			// Sidebar and editor in a split view controller (HIG sidebar, View › Show Sidebar).
			let sidebar = ProjectSidebar(project: project)
			self.sidebar = sidebar
			let split = ProjectSplitController()
			projectSplit = split
			split.splitView = VisibleDividerSplitView(hidesLastDivider: true)
			split.splitView.isVertical = true // a custom split view defaults to stacked panes
			split.splitView.dividerStyle = .thin
			let side = NSViewController()
			side.view = sidebar
			let main = NSViewController()
			main.view = content
			let sideItem = NSSplitViewItem(sidebarWithViewController: side)
			sideItem.minimumThickness = 180
			sideItem.canCollapse = true
			// Editor above the bottom panel (terminal).
			let center = NSSplitViewController()
			center.splitView = VisibleDividerSplitView()
			center.splitView.isVertical = false
			center.splitView.dividerStyle = .thin
			let editorItem = NSSplitViewItem(viewController: main)
			editorItem.minimumThickness = 120
			center.addSplitViewItem(editorItem)
			let bottom = NSViewController()
			let bottomPanel = PanelView.bottom()
			self.bottomPanel = bottomPanel
			bottom.view = bottomPanel
			let bottomItem = NSSplitViewItem(viewController: bottom)
			bottomItem.canCollapse = true
			bottomItem.minimumThickness = 100
			bottomItem.holdingPriority = .defaultLow + 10 // the editor takes window resizes
			center.addSplitViewItem(bottomItem)
			center.splitView.autosaveName = "ProjectBottomPanel"
			// Database and server browsers on the right.
			let inspector = NSViewController()
			let rightPanel = PanelView.inspector(project: project)
			self.rightPanel = rightPanel
			inspector.view = rightPanel
			// A sidebar item like the left one (same material). An inspector item keeps the height of
			// the tab bar free above itself twice.
			let inspectorItem = NSSplitViewItem(sidebarWithViewController: inspector)
			inspectorItem.holdingPriority = .defaultLow + 10 // the editor takes window resizes
			inspectorItem.minimumThickness = 240
			inspectorItem.canCollapse = true
			split.addSplitViewItem(sideItem)
			split.addSplitViewItem(NSSplitViewItem(viewController: center))
			split.addSplitViewItem(inspectorItem)
			split.splitView.autosaveName = "ProjectLayout" // new key: 0.4.6 and 0.4.7 saved stacked frames under the old one
			panels = (sideItem, inspectorItem, bottomItem)
			panelSplitViews = [split.splitView, center.splitView]
			window.contentViewController = split
			// The title is a toolbar item of its own width. The system's title keeps a wide
			// minimum, which leaves a gap between a short name and the buttons next to it.
			window.titleVisibility = .hidden
			window.setContentSize(NSSize(width: 1300, height: 800))
			window.tabbingMode = .preferred
			window.tabbingIdentifier = "project:" + project.url.path
		} else {
			window.contentView = content
		}
		window.isReleasedWhenClosed = false
		super.init()
		tabStrip.attach(to: window)
		statusBar.owner = self
		// Unified toolbar (HIG): sidebar button for projects, file name as the title, Find.
		let toolbar = NSToolbar(identifier: project == nil ? "Editor" : "ProjectEditor")
		toolbar.delegate = self
		toolbar.displayMode = .iconOnly
		toolbar.allowsUserCustomization = project != nil
		toolbar.autosavesConfiguration = project != nil
		window.toolbar = toolbar
		window.toolbarStyle = .unified
		sidebar?.onOpen = { url in (NSApp.delegate as? AppDelegate)?.open(url) }
		sidebar?.onOpenInSplit = { [weak self] url in
			guard let self else { return }
			(NSApp.delegate as? AppDelegate)?.open(url, inSplitOf: self)
		}
		sidebar?.onMoved = { from, to in (NSApp.delegate as? AppDelegate)?.filesMoved(from: from, to: to) }
		if let url = document.url { sidebar?.reveal(url) }
		projectSplit?.onToggleSidebar = { [weak self] in self?.toggleSidebarPanel() }
		observePanels()
		attachTerminal()
		window.delegate = self
		frameKeeper = WindowFrameKeeper(window, name: project.map { "project:" + $0.url.path } ?? "file")
		configure(first)
		window.closesPane = { [weak self] in self?.closeFocusedPane() ?? false }
		NotificationCenter.default.addObserver(self, selector: #selector(documentStateChanged(_:)),
		                                       name: FileDocument.stateDidChange, object: nil)
		bottomPanel?.onPick = { [weak self] section in
			if section == PanelView.terminalSection { self?.focusTerminal() }
		}
		NotificationCenter.default.addObserver(self, selector: #selector(remoteFilesChanged(_:)), name: .remoteFilesDidChange, object: nil)
		NotificationCenter.default.addObserver(self, selector: #selector(documentReplaced(_:)),
		                                       name: FileDocument.didReplace, object: nil)
#if DEBUG
		if ProcessInfo.processInfo.environment["MINORIDE_LATENCY"] == "1" {
			let monitor = LatencyMonitor(view: first.editor)
			monitor.onFrame = { [weak monitor] _ in
				guard let frames = monitor?.frames, frames.count % 100 == 0 else { return }
				let last = frames.suffix(100).sorted()
				print(String(format: "key to frame (last 100): p50 %.2f ms, p99 %.2f ms, max %.2f ms",
				             last[50] * 1000, last[98] * 1000, last[99] * 1000))
			}
			first.editor.latencyMonitor = monitor
		}
#endif
		first.editor.updateSize()
		updateTitle()
		project?.onTrustChange.append { [weak self] in
			if self?.project?.isTrusted == false {
				self?.gitHistoryWindow?.window.close()
				self?.gitBlameWindow?.window.close()
			}
			self?.updateTrustBanner()
			self?.statusBar.update()
			self?.updateBranchButton()
		}
		project?.onGitHeadChange.append { [weak self] in
			self?.updateBranchButton()
			self?.window.toolbar?.validateVisibleItems()
		}
		project?.onSyncChange.append { [weak self] in self?.updateSyncBadges() }
		project?.refreshSyncCounts()
		updateSyncBadges()
		project?.testResults.onOutcomeChange.append { [weak self] in self?.updateTestsButton() }
		project?.languageServers.onUpdate.append { [weak self] in self?.statusBar.updateLanguageServer() }
		statusBar.updateLanguageServer()
		if let problems = project?.problems {
			problems.onCounts.append { [weak self] in self?.statusBar.setProblems(errors: $0, warnings: $1) }
			statusBar.setProblems(errors: problems.counts.errors, warnings: problems.counts.warnings)
		}
		updateTrustBanner()
	}

	/// The tabs of the window group above the editor.
	private let tabStrip = FileTabStrip()

	/// Cursor position, language and the file's format under the editor.
	let statusBar = StatusBar()

	// MARK: Restricted Mode (D18)

	/// Bar in every tab of a project that is not trusted. Hiding it lasts for the tab.
	private let trustBanner = DiskBanner(symbol: "shield.lefthalf.filled", tint: .secondaryLabelColor, returnKey: false)
	private var trustBannerDismissed = false
	/// The header of an SQL file: connection, Run and Stop, and how the last statement ended.
	private var sqlBar: SQLConsoleBar?

	private func updateTrustBanner() {
		guard let project, !project.isTrusted, !trustBannerDismissed else {
			trustBanner.isHidden = true
			return
		}
		trustBanner.show(Strings.window.restrictedModeBanner, [
			(Strings.menu.trustProject, { [weak self] in self?.toggleProjectTrust(nil) }, false),
			(Strings.window.learnMore, { Self.openHelp(anchor: "restricted-mode") }, false),
			(Strings.window.hide, { [weak self] in self?.trustBannerDismissed = true }, true),
		])
	}

	static func openHelp(anchor: String) {
		guard let book = Bundle.main.object(forInfoDictionaryKey: "CFBundleHelpBookName") as? String else { return }
		NSHelpManager.shared.openHelpAnchor(anchor, inBook: book)
	}

	/// File › Trust Project… asks first. Restrict Project applies at once (the safe direction).
	@objc func toggleProjectTrust(_ sender: Any?) {
		guard let project else { return }
		if project.isTrusted {
			setTrust(false, project)
			return
		}
		let alert = NSAlert()
		alert.messageText = Strings.window.trustQuestion(project: project.name)
		alert.informativeText = Strings.window.trustInfo
		alert.addButton(withTitle: Strings.window.trust)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn else { return }
			self?.setTrust(true, project)
		}
	}

	private func setTrust(_ trusted: Bool, _ project: Project) {
		do {
			try project.setTrusted(trusted)
		} catch {
			NSAlert(error: error).beginSheetModal(for: window)
		}
	}

	/// Another document was saved over this window's file: its panes show that document.
	@objc private func documentReplaced(_ notification: Notification) {
		guard let old = notification.object as? FileDocument,
		      let new = notification.userInfo?[FileDocument.replacementKey] as? FileDocument else { return }
		for pane in panes where pane.document === old { replacePane(pane, with: new) }
	}

	/// Selects the focused pane's file in the project tree.
	func revealInSidebar() {
		if let url { sidebar?.reveal(url) }
	}

	static var editorFont: NSFont { EditorView.editorFont }

	/// Title, edited dot and disk bars follow the files of the panes.
	@objc private func documentStateChanged(_ notification: Notification) {
		guard let doc = notification.object as? FileDocument, panes.contains(where: { $0.document === doc }) else { return }
		for pane in panes where pane.document === doc {
			updateBanner(pane)
			updateRemoteBar(pane)
		}
		updateTitle()
	}

	private var placed = false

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
		window.makeFirstResponder(find.editor)
		// A project opened without a file: ready to type in the terminal.
		if url == nil { focusTerminal() }
	}

	/// Moves the focus to the pane showing `url`.
	func focus(_ url: URL) {
		if let pane = pane(showing: url) { window.makeFirstResponder(pane.editor) }
	}

	/// Shows a window just added as a tab (the tab group keeps its place, no centring).
	func showAsTab() {
		placed = true
		window.animationBehavior = .none // the tab in front is replaced, no new window appears
		matchLastTab()
		window.makeKeyAndOrderFront(nil)
		window.makeFirstResponder(editor)
		finishFirstFrame()
		NotificationCenter.default.post(name: .fileTabsDidChange, object: nil)
	}

	/// The tabs and the state of the toolbar buttons otherwise come a moment later, which made
	/// the top of the window flicker with every opened file.
	func finishFirstFrame() {
		tabStrip.reload()
		window.toolbar?.validateVisibleItems()
		updateBranchButton()
		window.layoutIfNeeded()
	}

	/// Every tab is a window of its own: its panels and tree take the look of the tab before it.
	private func matchLastTab() {
		applyPanels()
		window.layoutIfNeeded()
		if let sizes = project?.panelSizes, let panels, panelSplitViews.count == 2 {
			let (columns, rows) = (panelSplitViews[0], panelSplitViews[1])
			func set(_ size: CGFloat, _ item: NSSplitViewItem, _ position: CGFloat, _ divider: Int, _ split: NSSplitView) {
				let frame = item.viewController.view.frame
				let current = split.isVertical ? frame.width : frame.height
				if !item.isCollapsed, size > 0, abs(current - size) >= 1 { split.setPosition(position, ofDividerAt: divider) }
			}
			set(sizes.side, panels.side, sizes.side, 0, columns)
			set(sizes.inspector, panels.inspector, columns.bounds.width - sizes.inspector - columns.dividerThickness, 1, columns)
			set(sizes.bottom, panels.bottom, rows.bounds.height - sizes.bottom - rows.dividerThickness, 0, rows)
			window.layoutIfNeeded()
		}
		sidebar?.matchLastTab()
		revealInSidebar()
	}

	/// Right-click menu of the editor (AppKit adds Services for the selection).
	static func contextMenu(for editor: EditorView) -> NSMenu {
		let menu = NSMenu()
		let word = editor.rope.string(in: editor.lookUpRange).trimmingCharacters(in: .whitespacesAndNewlines)
		if !word.isEmpty, word.count <= 40, !word.contains("\n") {
			menu.item(Strings.window.lookUp(word: word), #selector(EditorView.lookUpSelection(_:)))
			menu.addItem(.separator())
		}
		if (editor.window?.delegate as? DocumentWindow)?.project != nil {
			menu.item(Strings.menu.jumpToDefinition, #selector(DocumentWindow.jumpToDefinition(_:)))
			menu.item(Strings.menu.findUsages, #selector(DocumentWindow.findUsages(_:)))
			menu.item(Strings.menu.quickActions, #selector(DocumentWindow.showQuickActions(_:)))
			menu.item(Strings.codeActions.rename.withEllipsis, #selector(DocumentWindow.renameSymbol(_:)))
			menu.item(Strings.menu.formatCode, #selector(DocumentWindow.formatCode(_:)))
			menu.addItem(.separator())
		}
		menu.item(Strings.common.cut, #selector(NSText.cut(_:)))
		menu.item(Strings.common.copy, #selector(NSText.copy(_:)))
		menu.item(Strings.common.paste, #selector(NSText.paste(_:)))
		menu.addItem(.separator())
		menu.item(Strings.menu.commentSelection, #selector(EditorView.toggleComment(_:)))
		menu.item(Strings.common.find.withEllipsis, #selector(DocumentWindow.showFind(_:)))
		menu.addItem(.separator())
		let speech = menu.item(Strings.window.speech, nil)
		speech.submenu = NSMenu(title: Strings.window.speech)
		speech.menuOrEmpty.item(Strings.window.startSpeaking, #selector(EditorView.startSpeaking(_:)))
		speech.menuOrEmpty.item(Strings.window.stopSpeaking, #selector(EditorView.stopSpeaking(_:)))
		MenuIcons.apply(to: menu)
		return menu
	}

	// MARK: Changes on disk

	func windowDidBecomeKey(_ notification: Notification) {
		matchLastTab()
		attachTerminal()
		documents.forEach { $0.checkDisk() }
		project?.refreshGitHead()
		project?.refreshSyncCounts()
		project?.madeGit?.filesChanged() // a commit or checkout while away
		if let url { project?.noteOpened(url) }
		updateBranchButton()
	}

	func windowDidResignKey(_ notification: Notification) { updateBranchButton() }

	/// Shows the pane's bar when its file changed or vanished on disk while it has unsaved changes.
	func updateBanner(_ pane: EditorPane) {
		let doc = pane.document
		guard doc.diskNotice != pane.shownNotice else { return }
		pane.shownNotice = doc.diskNotice
		switch doc.diskNotice {
		case nil: pane.banner.isHidden = true
		case .deleted:
			pane.banner.show(Strings.window.fileDeleted, [(Strings.common.ok, { doc.dismissDiskNotice() }, true)])
		case .changed:
			pane.banner.show(Strings.window.fileChanged, [
				(Strings.window.reload, { doc.reload() }, true),
				(Strings.window.keepMine, { doc.keepMine() }, true),
				(Strings.window.compare, { [weak self] in self?.compareWithDisk(doc) }, false),
			])
		}
	}

	// MARK: Panels

	/// Which panels are hidden is shared by all project windows, so switching tabs keeps the layout.
	private static let panelKeys = (side: "PanelSidebarHidden", inspector: "PanelInspectorHidden", bottom: "PanelBottomHidden")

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
	private func updatePanelButtons(sideShown: Bool? = nil, rightShown: Bool? = nil, bottomShown: Bool? = nil) {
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
		guard let panels, window.isFrontTab else { return }
		if window.isKeyWindow {
			let d = UserDefaults.standard
			d.set(panels.side.isCollapsed, forKey: Self.panelKeys.side)
			d.set(panels.inspector.isCollapsed, forKey: Self.panelKeys.inspector)
			d.set(panels.bottom.isCollapsed, forKey: Self.panelKeys.bottom)
		}
		guard animatingPanels == 0 else { return }
		// A hidden panel keeps the size it had.
		var sizes = project?.panelSizes ?? (0, 0, 0)
		if !panels.side.isCollapsed { sizes.side = panels.side.viewController.view.frame.width }
		if !panels.inspector.isCollapsed { sizes.inspector = panels.inspector.viewController.view.frame.width }
		if !panels.bottom.isCollapsed { sizes.bottom = panels.bottom.viewController.view.frame.height }
		project?.panelSizes = sizes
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

#if DEBUG
	var shownSections: [Int] { [bottomPanel?.selected ?? -1, rightPanel?.selected ?? -1] }

	/// Snapshot check: a click on the Terminal section puts the focus into the terminal.
	func checkTerminalFocus() {
		guard let bottomPanel else { return }
		panels?.bottom.isCollapsed = false
		for section in [PanelView.problemsSection, PanelView.terminalSection] {
			window.makeFirstResponder(find.editor)
			bottomPanel.click(section)
			print("section", section, "focus", window.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "none")
		}
	}

	/// Snapshot check: the status bar's bottom panel button stays visible inside the window with
	/// the bottom panel collapsed, also in a small window. Prints one line per window size.
	func checkBottomPanelButton() {
		guard let bottom = panels?.bottom else { return }
		let key = Self.panelKeys.bottom
		let saved = UserDefaults.standard.object(forKey: key)
		defer { UserDefaults.standard.set(saved, forKey: key) }
		bottom.isCollapsed = true
		for size in [NSSize(width: 1300, height: 800), NSSize(width: 400, height: 250)] {
			window.setContentSize(size)
			window.layoutIfNeeded()
			let frame = statusBar.bottomPanelButtonFrame
			let content = window.contentView?.bounds ?? .zero
			let ok = frame.map { $0.width > 0 && $0.height > 0 && content.contains($0) } ?? false
			print("bottom panel button", NSStringFromSize(content.size), frame.map(NSStringFromRect) ?? "hidden", ok ? "OK" : "FAIL")
		}
	}
#endif

#if DEBUG
	/// Snapshot check: the edges of the first toolbar items while the sidebar hides and shows again.
	func checkSidebarButtons(to path: String) {
		guard let side = panels?.side, let frame = window.contentView?.superview else { return }
		let key = Self.panelKeys.side
		let saved = UserDefaults.standard.object(forKey: key)
		panelSplitViews.forEach { $0.autosaveName = nil } // the settings are shared with the real application
		defer { UserDefaults.standard.set(saved, forKey: key) }
		func wait(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
		func viewers(in view: NSView) -> [NSView] {
			view.className.contains("ToolbarItemViewer") ? [view] : view.subviews.flatMap(viewers)
		}
		func report(_ step: String) {
			let edges = viewers(in: frame).map { $0.convert($0.bounds, to: nil) }.filter { $0.width > 0 }
				.sorted { $0.minX < $1.minX }.prefix(7).map { "\(Int($0.minX))-\(Int($0.maxX))" }
			print(step, "sidebar", side.isCollapsed ? "hidden" : "shown", "editor", Int(content.convert(content.bounds, to: nil).minX), "visible", window.occlusionState.contains(.visible), edges.joined(separator: " "))
		}
		func save(_ name: String) {
			guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { return }
			frame.cacheDisplay(in: frame.bounds, to: rep)
			try? rep.representation(using: .png, properties: [:])?
				.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-\(name).png")))
		}
		// The toolbar follows the sidebar only in a window that is shown.
		window.alphaValue = 0
		window.orderFrontRegardless()
		if side.isCollapsed { side.isCollapsed = false }
		panelSplitViews.first?.setPosition(320, ofDividerAt: 0)
		wait(1)
		report("start")
		save("shown")
		// The slide needs a display that is on, the end states do not.
		for collapsed in [true, false] {
			side.isCollapsed = collapsed
			wait(0.5)
			window.layoutIfNeeded()
			report("at once")
			save(collapsed ? "at-once-hidden" : "at-once-shown")
		}
		let minimum = side.minimumThickness
		side.minimumThickness = 1
		for width in [260, 200, 140, 60, 140, 200, 260] as [CGFloat] {
			panelSplitViews.first?.setPosition(width, ofDividerAt: 0)
			wait(0.1)
			report("step")
		}
		side.minimumThickness = minimum
		panelSplitViews.first?.setPosition(320, ofDividerAt: 0)
		for name in ["hidden", "again"] {
			NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: window.contentViewController, from: nil)
			for _ in 0..<14 {
				report(name)
				wait(0.03)
			}
			wait(1)
			window.layoutIfNeeded()
			report(name + " settled")
			save(name)
		}
	}
#endif

	@objc func toggleRightPanel(_ sender: Any?) {
		guard let item = panels?.inspector else { return }
		togglePanel(item)
	}

	/// View › Show Sidebar and the toolbar button.
	private func toggleSidebarPanel() {
		guard let item = panels?.side else { return }
		togglePanel(item)
	}

	@objc func toggleBottomPanel(_ sender: Any?) {
		guard let item = panels?.bottom else { return }
		let showing = item.isCollapsed
		if !showing, let terminal = project?.madeTerminal, let responder = window.firstResponder as? NSView,
		   responder.isDescendant(of: terminal.view) {
			window.makeFirstResponder(find.editor) // the focus doesn't stay in a hidden panel
		}
		togglePanel(item)
		if showing { focusBottomSection() } // still collapsed while it slides in
	}

	/// View › Panels: the section of the bottom panel with the number in the tag.
	@objc func showBottomSection(_ sender: NSMenuItem) {
		guard let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(sender.tag)
		if item.isCollapsed { togglePanel(item) }
		focusBottomSection()
	}

	/// View › Panels: a section of the right panel.
	@objc func showRightSection(_ sender: NSMenuItem) {
		guard let rightPanel, let item = panels?.inspector else { return }
		attachTerminal()
		rightPanel.select(sender.tag)
		if item.isCollapsed { togglePanel(item) }
	}

	/// The keyboard focus goes into the shown section, where it has something to type into or choose from.
	private func focusBottomSection() {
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
		if window.firstResponder === window { window.makeFirstResponder(find.editor) }
	}

	/// The Language Servers section of the bottom panel (status bar click).
	func showLanguageServers() {
		guard let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.languageServersSection)
		if item.isCollapsed { togglePanel(item) }
	}

#if DEBUG
	/// For `--snapshot`: the right panel, shown, with `section` selected.
	func showInspector(section: Int) -> NSView? {
		guard let rightPanel, let item = panels?.inspector else { return nil }
		item.isCollapsed = false
		attachTerminal()
		rightPanel.select(section)
		return rightPanel
	}
#endif

	/// The SQL section of the bottom panel.
	func showQueryPanel() {
		guard let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.querySection)
		if item.isCollapsed { togglePanel(item) }
	}

	/// Database › New SQL Query: an untitled SQL file in a tab of the project.
	@objc func newSQLQuery(_ sender: Any?) {
		guard let project else { return }
		(NSApp.delegate as? AppDelegate)?.newQuery(in: project)
	}

	/// Database › SQL History…
	@objc func showSQLHistory(_ sender: Any?) {
		guard let project else { return }
		if let open = project.historyWindow { return open.window.makeKeyAndOrderFront(nil) }
		let history = SQLHistoryWindow(history: project.databases.history)
		history.onOpen = { [weak project] sql in
			guard let project else { return }
			(NSApp.delegate as? AppDelegate)?.newQuery(in: project, text: sql)
		}
		history.onClose = { [weak project] in project?.historyWindow = nil }
		project.historyWindow = history
	}

	/// Database › Run SQL Statement: the selection, else the statement at the cursor.
	@objc func runSQLStatement(_ sender: Any?) {
		guard let project, document.text.language?.name == SyntaxLanguage.sql.name else { return }
		let editor = find.editor
		let selection = editor.selections.primary
		let sql = selection.isEmpty ? SQLStatements.statement(in: editor.rope.string, at: editor.caret, dialect: project.query.dialect)
			: editor.rope.string(in: selection.range)
		guard let sql else { return NSSound.beep() }
		showQueryPanel()
		project.query.run(sql)
	}

	@objc func stopSQLQuery(_ sender: Any?) { project?.madeQuery?.stop(sender) }

	/// The Tests section of the bottom panel, after a run with failures.
	func showTestResults() {
		guard let project, let bottomPanel, let item = panels?.bottom else { return }
		let terminalHadFocus = (window.firstResponder as? NSView)?.isDescendant(of: project.terminal.view) == true
		attachTerminal()
		bottomPanel.select(PanelView.testsSection)
		if item.isCollapsed { togglePanel(item) }
		// The focus doesn't stay in a hidden view.
		if terminalHadFocus { project.testResults.focus() }
	}

	/// Run › Show Debugger: the Debug section of the bottom panel.
	@objc func showDebugger(_ sender: Any?) {
		showDebugger()
		project?.debugPanel.focus()
	}

	/// The Debug section, with the focus left where it is.
	func showDebugger() {
		guard let project, let bottomPanel, let item = panels?.bottom else { return }
		let terminalHadFocus = (window.firstResponder as? NSView)?.isDescendant(of: project.terminal.view) == true
		attachTerminal()
		bottomPanel.select(PanelView.debugSection)
		if item.isCollapsed { togglePanel(item) }
		// The focus doesn't stay in a hidden view.
		if terminalHadFocus { project.debugPanel.focus() }
	}

	/// Git › Show Changes: the Git section of the bottom panel, with the commit message focused.
	@objc func showGitChanges(_ sender: Any?) {
		guard let project, let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.gitSection)
		if item.isCollapsed { togglePanel(item) }
		project.git.focus()
	}

	/// The Git menu's commands, with the panel shown for their progress and messages.
	@objc func gitFetch(_ sender: Any?) { withGitPanel { $0.fetch(sender) } }
	@objc func gitPull(_ sender: Any?) { withGitPanel { $0.pull(sender) } }
	@objc func gitPush(_ sender: Any?) { withGitPanel { $0.push(sender) } }
	@objc func gitPushTo(_ sender: Any?) { withGitPanel { $0.pushTo(sender) } }
	@objc func gitShowRemotes(_ sender: Any?) { withGitPanel { $0.showRemotes(sender) } }
	@objc func gitUploadChanges(_ sender: Any?) { withGitPanel { $0.uploadChanges(sender) } }
	@objc func gitNewBranch(_ sender: Any?) { withGitPanel { $0.newBranch(sender) } }
	@objc func gitCherryPick(_ sender: Any?) { withGitPanel { $0.showCherryPick(sender) } }
	@objc func gitInteractiveRebase(_ sender: Any?) { withGitPanel { $0.showInteractiveRebase(sender) } }
	@objc func gitStash(_ sender: Any?) { withGitPanel { $0.stashChanges(sender) } }
	@objc func gitShowStashes(_ sender: Any?) { withGitPanel { $0.showStashes(sender) } }

	/// The open file when Git may run for it: the project is a trusted repository (`gitHead` is
	/// set only then) and the file lies inside it. A file outside belongs to a repository the
	/// user never trusted, and its config could name programs to run.
	private var gitFileURL: URL? {
		guard let project, project.gitHead != nil, let url = document.url, project.containsResolved(url) else { return nil }
		return url
	}

	/// Git › History… and Blame…: of the file open in the editor.
	@objc func showGitHistory(_ sender: Any?) {
		guard let url = gitFileURL else { return }
		gitHistoryWindow?.window.close()
		let history = GitHistoryWindow(file: url)
		history.onClose = { [weak self] in self?.gitHistoryWindow = nil }
		gitHistoryWindow = history
	}

	@objc func showRepositoryHistory(_ sender: Any?) {
		guard let url = gitFileURL else { return }
		gitHistoryWindow?.window.close()
		let history = GitHistoryWindow(file: url, wholeRepository: true, project: project)
		history.onClose = { [weak self] in self?.gitHistoryWindow = nil }
		gitHistoryWindow = history
	}

	@objc func showGitBlame(_ sender: Any?) {
		guard let url = gitFileURL else { return }
		gitBlameWindow?.window.close()
		let blame = GitBlameWindow(file: url)
		blame.onClose = { [weak self] in self?.gitBlameWindow = nil }
		gitBlameWindow = blame
	}

	private var gitHistoryWindow: GitHistoryWindow?
	private var gitBlameWindow: GitBlameWindow?

	private func withGitPanel(_ command: @escaping (GitPanel) -> Void) {
		guard let git = project?.git else { return }
		showGitChanges(nil)
		git.whenRead { [weak git] in git.map(command) }
	}

	/// View › New Terminal Tab (⌃⇧`): another shell in the bottom panel.
	@objc func newTerminalTab(_ sender: Any?) {
		showTerminal()?.newTab()
	}

	/// Opens the Terminal section of the bottom panel.
	func showTerminal() -> ProjectTerminal? {
		guard let project, let bottomPanel, let item = panels?.bottom else { return nil }
		attachTerminal()
		bottomPanel.select(PanelView.terminalSection)
		if item.isCollapsed { togglePanel(item) }
		return project.terminal
	}

	/// Find in Folder… of the sidebar: the Search section limited to `folder` ("" = project).
	func findInProject(folder: String) {
		guard let project, let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.searchSection)
		if item.isCollapsed { togglePanel(item) }
		project.findInFiles.focus(folder: folder)
	}

	/// Edit › Find › Find in Project… (⇧⌘F): the Search section of the bottom panel, with the
	/// editor's selection as the query.
	@objc func findInProject(_ sender: Any?) {
		guard let project, let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.searchSection)
		if item.isCollapsed { togglePanel(item) }
		let s = find.editor.selections.primary
		let selection = s.isEmpty ? nil : find.editor.rope.string(in: s.range)
		project.findInFiles.focus(query: selection)
	}

	/// Navigate › Show TODOs: the Search section with the TODO, FIXME, HACK and XXX markers of the project.
	@objc func showTodos(_ sender: Any?) {
		guard let project, let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.searchSection)
		if item.isCollapsed { togglePanel(item) }
		project.findInFiles.showTodos()
	}

	/// The project's terminal (shared by its tabs) moves into the tab in front.
	private func attachTerminal() {
		guard let project, let bottomPanel else { return }
		bottomPanel.setContent(at: PanelView.terminalSection) { project.terminal.view }
		bottomPanel.setContent(at: PanelView.searchSection) { project.findInFiles.view }
		bottomPanel.setContent(at: PanelView.usagesSection) { project.usages.view }
		bottomPanel.setContent(at: PanelView.problemsSection) { project.problems.view }
		bottomPanel.setContent(at: PanelView.testsSection) { project.testResults.view }
		bottomPanel.setContent(at: PanelView.debugSection) { project.debugPanel.view }
		bottomPanel.setContent(at: PanelView.gitSection) { project.git.view }
		bottomPanel.setContent(at: PanelView.dockerSection) { project.docker.view }
		bottomPanel.setContent(at: PanelView.querySection) { project.query.view }
		rightPanel?.setContent(at: 0) { project.databaseBrowser.view }
		bottomPanel.setContent(at: PanelView.languageServersSection) { project.languageServersPanel.view }
		bottomPanel.setContent(at: PanelView.outlineSection) { project.outline.view }
		bottomPanel.setContent(at: PanelView.bookmarksSection) { project.bookmarks.view }
		bottomPanel.setContent(at: PanelView.hierarchySection) { project.hierarchy.view }
		bottomPanel.setContent(at: PanelView.xdebugSection) { project.xdebug.view }
		bottomPanel.setContent(at: PanelView.callsSection) { project.calls.view }
		project.outline.show(document)
	}

	// MARK: Navigation

	@objc func jumpToDefinition(_ sender: Any?) { focusedPane.navigation?.jump(.definition) }
	@objc func jumpToImplementation(_ sender: Any?) { focusedPane.navigation?.jump(.implementation) }
	@objc func jumpToTypeDefinition(_ sender: Any?) { focusedPane.navigation?.jump(.typeDefinition) }
	@objc func findUsages(_ sender: Any?) { focusedPane.navigation?.findUsages() }
	@objc func jumpToCounterpart(_ sender: Any?) { focusedPane.navigation?.jumpToCounterpart() }
	@objc func showDocumentation(_ sender: Any?) { focusedPane.hover?.invoke() }
	@objc func showParameterInfo(_ sender: Any?) { focusedPane.signatureHelp?.invoke() }
	@objc func showQuickActions(_ sender: Any?) { focusedPane.codeActions?.showActions() }
	@objc func renameSymbol(_ sender: Any?) { focusedPane.codeActions?.rename() }
	@objc func extractMethod(_ sender: Any?) { focusedPane.codeActions?.extractMethod() }
	@objc func moveClass(_ sender: Any?) { focusedPane.codeActions?.moveClass() }
	@objc func changeSignature(_ sender: Any?) { focusedPane.codeActions?.changeSignature() }
	@objc func extractVariable(_ sender: Any?) { focusedPane.codeActions?.extractVariable() }
	@objc func inlineVariable(_ sender: Any?) { focusedPane.codeActions?.inlineVariable() }
	@objc func safeDelete(_ sender: Any?) { focusedPane.codeActions?.safeDelete() }
	@objc func formatCode(_ sender: Any?) { focusedPane.codeActions?.format() }

	/// Navigate › Next Problem (F2) / Previous Problem (⇧F2) in the focused file, with its message.
	@objc func nextProblem(_ sender: Any?) { goToProblem(forward: true) }
	@objc func previousProblem(_ sender: Any?) { goToProblem(forward: false) }

	private func goToProblem(forward: Bool) {
		let pane = focusedPane
		guard let d = pane.editor.goToDiagnostic(forward: forward) else { return }
		pane.hover?.showProblems(at: d)
	}

	/// Navigate › Go to Line (⌘L): "42" or "42:7".
	@objc func goToLine(_ sender: Any?) {
		let editor = focusedPane.editor
		let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
		field.stringValue = String(editor.rope.line(containing: editor.selections.primary.head) + 1)
		field.setAccessibilityLabel(Strings.menu.goToLine)
		let alert = NSAlert()
		alert.messageText = Strings.menu.goToLine
		alert.accessoryView = field
		alert.addButton(withTitle: Strings.menu.goToLine)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, let self,
			      let offset = Self.offset(of: field.stringValue, in: editor.rope) else { return }
			recordJump()
			editor.reveal(offset..<offset)
			window.makeFirstResponder(editor)
		}
	}

	/// The byte offset of "line" or "line:column" (both from 1), kept inside the text.
	static func offset(of target: String, in rope: Rope) -> Int? {
		let parts = target.split(separator: ":").map { Int($0.trimmingCharacters(in: .whitespaces)) }
		guard let first = parts.first, let line = first else { return nil }
		let index = min(max(line, 1), rope.lineCount) - 1
		let start = rope.offset(ofLine: index)
		let end = index + 1 < rope.lineCount ? rope.offset(ofLine: index + 1) - 1 : rope.byteCount
		let column = parts.count > 1 ? max(parts[1] ?? 1, 1) - 1 : 0
		let units = min(rope.utf16Offset(ofByte: start) + min(column, rope.byteCount), rope.utf16Offset(ofByte: end))
		return rope.byteOffset(ofUTF16: units)
	}

	/// The branch button of the toolbar: the menu of the Git panel.
	func showBranches(from anchor: NSView) {
		guard let project, project.isTrusted else { return }
		showGitChanges(nil)
		project.git.popUpBranches(from: anchor)
	}

	/// Navigate › Show Problems: the Problems section of the bottom panel.
	@objc func showProblems(_ sender: Any?) {
		guard let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.problemsSection)
		if item.isCollapsed { togglePanel(item) }
	}

	/// Navigate › Show Outline: the declarations of the open file in the bottom panel.
	@objc func showOutline(_ sender: Any?) {
		guard let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.outlineSection)
		if item.isCollapsed { togglePanel(item) }
		project?.outline.focus()
	}

	/// Navigate › Type Hierarchy (⌃H): the parents and descendants of the PHP type at the caret.
	@objc func showTypeHierarchy(_ sender: Any?) {
		guard let project, let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.hierarchySection)
		if item.isCollapsed { togglePanel(item) }
		let pane = focusedPane
		project.hierarchy.show(pane.document, at: pane.editor.caret)
		project.hierarchy.focus()
	}

	/// Navigate › Call Hierarchy (⌃⌥H): the callers and callees of the PHP function at the caret.
	@objc func showCallHierarchy(_ sender: Any?) {
		guard let project, let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.callsSection)
		if item.isCollapsed { togglePanel(item) }
		let pane = focusedPane
		project.calls.show(pane.document, at: pane.editor.caret)
		project.calls.focus()
	}

	/// Run › Check Xdebug Setup…: the Xdebug section of the bottom panel, which checks PHP.
	@objc func showXdebugCheck(_ sender: Any?) {
		guard let project, let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.xdebugSection)
		if item.isCollapsed { togglePanel(item) }
		project.xdebug.run(verify: false)
	}

	/// Navigate › Next Bookmark (F3) / Previous Bookmark (⇧F3), on into other files after the last one.
	@objc func nextBookmark(_ sender: Any?) { goToBookmark(forward: true) }
	@objc func previousBookmark(_ sender: Any?) { goToBookmark(forward: false) }

	private func goToBookmark(forward: Bool) {
		guard let bookmarks = project?.bookmarks, let stop = bookmarks.stop(from: focusedPane, forward: forward) else { return NSSound.beep() }
		recordJump()
		bookmarks.go(to: stop)
	}

	/// Navigate › Analyze Project with PHPStan, or stop the running analysis.
	@objc func analyzeProject(_ sender: Any?) {
		guard let analysis = project?.phpstan else { return }
		if analysis.isRunning { return analysis.stop() }
		showProblems(sender)
		analysis.analyseProject()
	}

	/// File › Toolchains…: a sheet with the project's PHP and Go.
	@objc func showToolchains(_ sender: Any?) {
		guard let project, project.isTrusted, window.attachedSheet == nil else { return }
		let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
		let view = ToolchainsView(project: project) { [weak self, weak sheet] in
			if let sheet { self?.window.endSheet(sheet) }
		}
		let controller = NSHostingController(rootView: view)
		controller.sizingOptions = .preferredContentSize
		sheet.contentViewController = controller
		window.beginSheet(sheet)
	}

	/// Before a jump away from the focused place (Back returns there).
	func recordJump() { project?.jumps.record(from: self) }

	@objc func navigateBack(_ sender: Any?) { project?.jumps.goBack(in: self) }
	@objc func navigateForward(_ sender: Any?) { project?.jumps.goForward(in: self) }

	/// Navigate › Recent Files… (⌃⌘E): Open Quickly over the files opened lately.
	@objc func showRecentFiles(_ sender: Any?) { showQuickOpen(.recentFiles) }

	/// Navigate › Go to Symbol (⌥⌘O): classes, functions and members by name.
	@objc func goToSymbol(_ sender: Any?) { showQuickOpen(.symbols) }

	/// Navigate › Search Everywhere (Shift twice): files, symbols and actions in one list.
	@objc func searchEverywhere(_ sender: Any?) { showQuickOpen(.everything) }

	/// Help › Find Action (⇧⌘A): any enabled menu command by name.
	@objc func findAction(_ sender: Any?) { showQuickOpen(.actions) }

	private func showQuickOpen(_ mode: QuickOpenPanel.Mode) {
		guard let project else { return }
		if let quickOpen, quickOpen.mode == mode { return quickOpen.makeKeyAndOrderFront(nil) }
		quickOpen?.close()
		let panel = QuickOpenPanel(project: project, owner: self, mode: mode)
		quickOpen = panel
		panel.show(over: window)
	}

	/// The Usages section of the bottom panel with a new search.
	func showUsages(_ name: String, _ search: @escaping @MainActor () async -> [NavigationTarget]?) {
		guard let project, let bottomPanel, let item = panels?.bottom else { return }
		attachTerminal()
		bottomPanel.select(PanelView.usagesSection)
		if item.isCollapsed { togglePanel(item) }
		project.usages.show(name, search)
	}

	private func focusTerminal(evenIfCollapsed: Bool = false) {
		guard let project, let bottom = panels?.bottom, evenIfCollapsed || !bottom.isCollapsed else { return }
		attachTerminal()
		project.terminal.focus()
	}

	/// Panels slide in and out unless Reduce Motion is on.
	private func togglePanel(_ item: NSSplitViewItem) {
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
		updatePanelButtons(sideShown: item === panels?.side ? !collapse : nil,
		                   rightShown: item === panels?.inspector ? !collapse : nil,
		                   bottomShown: item === panels?.bottom ? !collapse : nil)
	}

	func validateMenuItem(_ item: NSMenuItem) -> Bool {
		switch item.action {
		case #selector(toggleBottomPanel(_:)):
			guard let bottom = panels?.bottom else { return false }
			item.title = bottom.isCollapsed ? Strings.panel.showBottomPanel : Strings.panel.hideBottomPanel
		case #selector(closeEditorSplit(_:)):
			return splitEditor != nil
		case #selector(jumpToDefinition(_:)): return focusedPane.navigation?.supports(.definition) ?? false
		case #selector(jumpToImplementation(_:)): return focusedPane.navigation?.supports(.implementation) ?? false
		case #selector(jumpToTypeDefinition(_:)): return focusedPane.navigation?.supports(.typeDefinition) ?? false
		case #selector(findUsages(_:)): return focusedPane.navigation?.supports(.references) ?? false
		case #selector(jumpToCounterpart(_:)): return focusedPane.navigation?.counterparts?() != nil
		case #selector(showDocumentation(_:)): return focusedPane.hover?.isAvailable ?? false
		case #selector(showParameterInfo(_:)): return focusedPane.signatureHelp?.isAvailable ?? false
		case #selector(showQuickActions(_:)): return focusedPane.codeActions?.canShowActions ?? false
		case #selector(renameSymbol(_:)): return focusedPane.codeActions?.canRename ?? false
		case #selector(extractMethod(_:)): return focusedPane.codeActions?.canExtractMethod ?? false
		case #selector(moveClass(_:)): return focusedPane.codeActions?.canMoveClass ?? false
		case #selector(changeSignature(_:)): return focusedPane.codeActions?.canChangeSignature ?? false
		case #selector(extractVariable(_:)): return focusedPane.codeActions?.canExtractVariable ?? false
		case #selector(inlineVariable(_:)): return focusedPane.codeActions?.canInlineVariable ?? false
		case #selector(safeDelete(_:)): return focusedPane.codeActions?.canSafeDelete ?? false
		case #selector(formatCode(_:)): return focusedPane.codeActions?.canFormat ?? false
		case #selector(navigateBack(_:)): return project?.jumps.canGoBack ?? false
		case #selector(nextProblem(_:)), #selector(previousProblem(_:)): return focusedPane.editor.document.hasDiagnostics
		case #selector(showTypeHierarchy(_:)), #selector(showCallHierarchy(_:)):
			return project != nil && focusedPane.document.url.map { PHPAutoload.isPHP($0.path) } == true
		case #selector(showProblems(_:)), #selector(showOutline(_:)), #selector(showTodos(_:)), #selector(showBottomSection(_:)), #selector(showRightSection(_:)),
		     #selector(nextBookmark(_:)), #selector(previousBookmark(_:)): return project != nil
		case #selector(analyzeProject(_:)):
			let running = project?.phpstan.isRunning == true
			item.title = running ? Strings.phpstan.stopAnalysis : Strings.phpstan.analyzeProject
			return running || project?.phpstan.canAnalyse == true
		case #selector(navigateForward(_:)): return project?.jumps.canGoForward ?? false
		case #selector(showRecentFiles(_:)): return project != nil
		case #selector(showLocalHistory(_:)):
			return document.url != nil && FileDocument.history != nil
		case #selector(openQuickly(_:)), #selector(searchEverywhere(_:)), #selector(goToSymbol(_:)), #selector(findAction(_:)), #selector(findInProject(_:)), #selector(newTerminalTab(_:)):
			return project != nil
		case #selector(showToolchains(_:)): return project?.isTrusted == true
		case #selector(newSQLQuery(_:)), #selector(showSQLHistory(_:)): return project != nil
		case #selector(runSQLStatement(_:)):
			return project != nil && document.text.language?.name == SyntaxLanguage.sql.name
		case #selector(stopSQLQuery(_:)): return project?.madeQuery?.isRunning == true
		case #selector(toggleProjectTrust(_:)):
			guard let project else { return false }
			item.title = project.isTrusted ? Strings.window.restrictProject : Strings.menu.trustProject
		case #selector(toggleRightPanel(_:)):
			guard let right = panels?.inspector else { return false }
			item.title = right.isCollapsed ? Strings.panel.showRightPanel : Strings.panel.hideRightPanel
		case #selector(gitFetch(_:)), #selector(gitPull(_:)), #selector(gitPush(_:)), #selector(gitPushTo(_:)), #selector(gitShowRemotes(_:)), #selector(gitUploadChanges(_:)), #selector(gitNewBranch(_:)), #selector(gitStash(_:)), #selector(gitShowStashes(_:)), #selector(gitCherryPick(_:)), #selector(gitInteractiveRebase(_:)):
			return project?.gitHead != nil // set only in a trusted repository
		case #selector(showDeletedFiles(_:)):
			return project != nil && FileDocument.history != nil
		case #selector(uploadToServer(_:)):
			return project?.isTrusted == true && document.url != nil
		case #selector(compareWithFile(_:)):
			return document.url != nil
		case #selector(compareWithBranch(_:)), #selector(showGitHistory(_:)), #selector(showRepositoryHistory(_:)), #selector(showGitBlame(_:)):
			return gitFileURL != nil
		default: return validateRunItem(item.action) ?? validateDebugItem(item.action, item: item) ?? true
		}
		return true
	}

	private var historyWindow: LocalHistoryWindow?
	private weak var quickOpen: QuickOpenPanel?

	/// File › Open Quickly… (⇧⌘O): a project file by name.
	@objc func openQuickly(_ sender: Any?) { showQuickOpen(.files) }

	/// File › Local History…: saved versions of the focused file.
	@objc func showLocalHistory(_ sender: Any?) {
		if let historyWindow, historyWindow.document === document { return historyWindow.window.makeKeyAndOrderFront(nil) }
		historyWindow?.window.close()
		let history = LocalHistoryWindow(document: document)
		history.onClose = { [weak self] in self?.historyWindow = nil }
		historyWindow = history
	}

	@objc func showDeletedFiles(_ sender: Any?) {
		guard let folder = project?.root.url else { return }
		deletedFilesWindow?.window.close()
		let deleted = DeletedFilesWindow(folder: folder)
		deleted.onClose = { [weak self] in self?.deletedFilesWindow = nil }
		deleted.onRestored = { url in (NSApp.delegate as? AppDelegate)?.open(url) }
		deletedFilesWindow = deleted
	}

	private var deletedFilesWindow: DeletedFilesWindow?

	/// Diff of the file on disk against the editor's text, in its own window.
	func compareWithDisk(_ doc: FileDocument) {
		guard let url = doc.url, let disk = doc.diskText() else { return }
		let name = url.lastPathComponent
		present(CompareWindow(title: name, old: disk, new: doc.text.rope.string,
		                      oldLabel: Strings.window.onDisk(name: name), newLabel: Strings.common.inEditor(name: name),
		                      onRevert: CompareSources.editorRevert(doc)))
	}

	@objc func compareWithFile(_ sender: Any?) {
		guard document.url != nil else { return }
		let panel = NSOpenPanel()
		panel.canChooseDirectories = false
		panel.allowsMultipleSelection = false
		panel.beginSheetModal(for: window) { [weak self] result in
			guard result == .OK, let self, let url = panel.url, let compare = CompareSources.compare(self.document, withFile: url) else { return }
			self.present(compare)
		}
	}

	@objc func compareWithBranch(_ sender: Any?) {
		guard gitFileURL != nil else { return }
		CompareSources.compare(document, withBranchIn: window) { [weak self] in self?.present($0) }
	}

	private func present(_ compare: CompareWindow) {
		compare.onClose = { [weak self] in self?.compareWindow = nil }
		compareWindow?.window.close()
		compareWindow = compare
	}

	// MARK: Format changes (Format menu, the focused pane's file)

	func setLineEnding(_ eol: LineEnding) { document.setLineEnding(eol) }

	func setIndent(style: IndentStyle, size: Int) {
		var format = document.format
		format.indentStyle = style
		format.indentSize = size
		guard style != document.format.indentStyle || (style == .space && size != document.format.indentSize) else { return }
		let doc = document, editor = find.editor
		let old = editor.textIndentation
		let apply = {
			doc.formatChosenByUser = true
			doc.format = format
		}
		// A file is never left indented in two ways: all of it follows, or nothing changes.
		guard !doc.text.isReadOnly, !editor.indentationEdits(from: old, to: format).isEmpty else { return apply() }
		let alert = NSAlert()
		alert.messageText = Strings.format.reformatQuestion
		alert.informativeText = Strings.format.reformatDetail
		alert.addButton(withTitle: Strings.format.reformat)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { response in
			guard response == .alertFirstButtonReturn else { return }
			apply()
			editor.applyIndentation(from: old, to: format)
		}
	}

	func setTabWidth(_ width: Int) {
		document.formatChosenByUser = true
		document.format.tabWidth = width
	}

	// MARK: Find (Edit › Find. The window delegate is in the responder chain of the editor and the bar)

	private func makeFindBar() -> FindBar {
		let bar = FindBar(controller: find)
		bar.isHidden = true
		bar.setContentHuggingPriority(.required, for: .vertical)
		bar.onClose = { [weak self] in self?.hideFindBar() }
		content.insertArrangedSubview(bar, at: 1) // under the trust banner
		findBar = bar
		return bar
	}

	func showFindBar(replace: Bool) {
		if find.query.text.isEmpty, let text = FindPasteboard.read() { find.query.text = text }
		let findBar = findBarView
		let opening = findBar.isHidden
		findBar.isHidden = false
		findBar.showsReplace = replace
		find.showsHighlights = true
		if opening { find.refresh() }
		findBar.syncFromController()
		window.makeFirstResponder(findBar.findField)
		findBar.findField.currentEditor()?.selectAll(nil)
	}

	func hideFindBar() {
		findBar?.isHidden = true
		find.showsHighlights = false
		window.makeFirstResponder(find.editor)
	}

	/// The terminal that has the keyboard focus (or its find field), find commands go to it.
	private var findingTerminal: TerminalView? {
		var view = window.firstResponder as? NSView
		while let v = view {
			if let terminal = v as? TerminalView { return terminal }
			view = v.superview
		}
		return nil
	}

	@objc func showFind(_ sender: Any?) {
		if let terminal = findingTerminal { terminal.showFind() } else { showFindBar(replace: false) }
	}

	@objc func showFindAndReplace(_ sender: Any?) {
		if let terminal = findingTerminal { terminal.showFind() } else { showFindBar(replace: true) }
	}

	@objc func findNextMatch(_ sender: Any?) {
		if let terminal = findingTerminal { terminal.step(forward: true) } else { findAgain(forward: true) }
	}

	@objc func findPreviousMatch(_ sender: Any?) {
		if let terminal = findingTerminal { terminal.step(forward: false) } else { findAgain(forward: false) }
	}

	private func findAgain(forward: Bool) {
		if let text = FindPasteboard.read(), !isFindBarShown, text != find.query.text {
			find.query.text = text // another app changed the shared query
		}
		guard !find.query.text.isEmpty else { return showFindBar(replace: false) }
		if find.matches.isEmpty && find.error == nil { find.refresh() }
		Task { await find.findNext(forward: forward) }
	}

	@objc func useSelectionForFind(_ sender: Any?) {
		find.useSelection()
		FindPasteboard.write(find.query.text)
		findBar?.syncFromController()
	}

	@objc func useSelectionForReplace(_ sender: Any?) {
		let s = find.editor.selections.primary
		guard !s.isEmpty else { return }
		find.replacement = find.editor.rope.string(in: s.range)
		findBar?.syncFromController()
	}

	// MARK: Saving

	@discardableResult
	func save() -> Bool { save(document) }

	/// Save (⌘S) of a file whose settings ask for format on save: formats it first when it can
	/// (waiting at most 2 s for a language server, 10 s for a PHP tool), then saves that file
	/// and calls `done` with whether it was written.
	func formatAndSave(_ done: @escaping @MainActor (Bool) -> Void) {
		let pane = focusedPane, doc = pane.document
		guard doc.url != nil, doc.format.formatOnSave, let actions = pane.codeActions, actions.canFormat else { return done(save(doc)) }
		let wasEdited = doc.isEdited
		Task {
			try? await actions.formatForSave()
			// Changes given up while formatting are not written.
			guard !wasEdited || doc.isEdited else { return }
			done(save(doc))
		}
	}

	@discardableResult
	func saveAs() -> Bool { saveAs(document) }

	private func save(_ doc: FileDocument) -> Bool {
		guard let url = doc.url else { return saveAs(doc) }
		return write(doc, to: url)
	}

	private func saveAs(_ doc: FileDocument) -> Bool {
		let panel = NSSavePanel()
		panel.nameFieldStringValue = doc.url?.lastPathComponent ?? Strings.window.untitled
		if let dir = doc.url?.deletingLastPathComponent() { panel.directoryURL = dir }
		guard panel.runModal() == .OK, let chosen = panel.url else { return false }
		// One model per file: the open document of that path gives way to this one.
		if let other = FileDocument.document(for: chosen), other !== doc, other.isEdited {
			let alert = NSAlert()
			alert.messageText = Strings.window.replaceUnsavedQuestion(name: chosen.lastPathComponent)
			alert.informativeText = Strings.window.unsavedChangesLost
			alert.addButton(withTitle: Strings.common.replace)
			alert.addButton(withTitle: Strings.common.cancel)
			guard alert.runModal() == .alertFirstButtonReturn else { return false }
		}
		return write(doc, to: chosen)
	}

	func write(_ doc: FileDocument, to url: URL) -> Bool {
		if let char = TextFile.firstUnencodable(doc.text.rope.string, charset: doc.format.charset) {
			askToSaveAsUTF8(doc, to: url, char: char)
			return false // the sheet saves (or not) when answered
		}
		do {
			try doc.write(to: url)
			if RemoteCopy(at: url) == nil { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
			return true
		} catch {
			NSAlert(error: error).beginSheetModal(for: window)
			return false
		}
	}

	/// The text has characters the file's charset cannot store: saving would turn them into
	/// "?", so offer UTF-8 instead.
	private func askToSaveAsUTF8(_ doc: FileDocument, to url: URL, char: Character) {
		let alert = NSAlert()
		let charset = doc.format.charset.rawValue.uppercased()
		alert.messageText = Strings.window.unsupportedCharacters(name: url.lastPathComponent, encoding: charset, character: String(char))
		alert.informativeText = Strings.window.unsupportedCharactersInfo(encoding: charset)
		alert.addButton(withTitle: Strings.window.saveAsUTF8)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard response == .alertFirstButtonReturn, let self else { return }
				doc.format.charset = .utf8
				_ = self.write(doc, to: url)
			}
		}
	}

	@objc func renameProject(_ sender: Any?) {
		guard let project else { return }
		let alert = NSAlert()
		alert.messageText = Strings.window.renameProject
		alert.informativeText = Strings.window.renameProjectInfo
		let field = NSTextField(string: project.name)
		field.frame = NSRect(x: 0, y: 0, width: 360, height: 24)
		alert.accessoryView = field
		alert.addButton(withTitle: Strings.common.ok)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.window.initialFirstResponder = field
		alert.beginSheetModal(for: window) { [weak self] response in
			guard response == .alertFirstButtonReturn, self != nil else { return }
			project.rename(field.stringValue)
			// Every window of the project shows the name, not only this one.
			(NSApp.delegate as? AppDelegate)?.documents.filter { $0.project === project }.forEach { $0.updateTitle() }
		}
	}

	private func updateSQLBar(_ show: Bool) {
		if show, sqlBar == nil, let project {
			let bar = SQLConsoleBar(query: project.query)
			sqlBar = bar
			content.insertArrangedSubview(bar, at: 1)
		}
		sqlBar?.isHidden = !show
	}

	/// Title and tab follow the focused pane's file. Its format is in the status bar.
	func updateTitle() {
		let doc = document
		let isSQL = project != nil && doc.text.language?.name == SyntaxLanguage.sql.name
		let isConsole = isSQL && doc.url == nil
		let name = isConsole ? Strings.database.sqlConsole : doc.url?.lastPathComponent ?? project?.name ?? Strings.window.untitled
		updateSQLBar(isSQL)
		// Only the Dock menu, the Window menu and Mission Control show this, to tell projects apart.
		window.title = project.map { doc.url == nil && !isConsole ? $0.name : "\($0.name) — \(name)" } ?? name
		titleLabel.stringValue = project?.name ?? name
		titleLabel.toolTip = project?.url.path ?? doc.url?.path
		updateTitleWidth()
		statusBar.update()
		window.representedURL = doc.url
		window.tab.title = isConsole ? name : project.map { doc.url == nil ? $0.name : name } ?? name
		// The dot in the close button: any file of the window has unsaved changes.
		let edited = panes.contains { $0.document.isEdited }
		if window.isDocumentEdited != edited { window.isDocumentEdited = edited }
		NotificationCenter.default.post(name: .fileTabsDidChange, object: nil)
	}

	/// As wide as its text with a margin, up to a limit.
	private func updateTitleWidth() {
		let width = max(28, min(ceil(titleLabel.intrinsicContentSize.width) + 12, Self.maxTitleWidth)) // the toolbar centers a narrower item
		if titleWidth.constant != width { titleWidth.constant = width }
	}

	/// The empty item before the sidebar button fills what the window buttons leave of the sidebar,
	/// so the button follows its edge also while the sidebar slides. A flexible space would spread
	/// next to a hidden sidebar.
	private func updateSidebarSpace() {
		guard let split = panelSplitViews.first, split.arrangedSubviews.count > 1 else { return }
		let edge = isSidebarCollapsed && animatingPanels == 0 ? 0 : split.arrangedSubviews[1].frame.minX - split.dividerThickness
		let width = max(1, edge - Self.toolbarWidthBesideSpace)
		if sidebarSpaceWidth.constant != width { sidebarSpaceWidth.constant = width }
	}

	// MARK: Closing

	/// An edited file asks before it closes with its last editor.
	func needsConfirm(_ doc: FileDocument, closing editors: [EditorView]) -> Bool {
		(doc.isEdited || project?.remoteFiles.hasChanges(doc) == true) && doc.text.views.allSatisfy { view in editors.contains { $0 === view } }
	}

	/// HIG save dialog as a sheet: Save (default) / Cancel / Don't Save. Completion gets true
	/// when the file may close.
	func confirmSave(_ doc: FileDocument, _ completion: @escaping (Bool) -> Void) {
		if let url = doc.url { focus(url) }
		if project?.remoteFiles.copy(of: doc) != nil { return confirmUpload(doc, completion) }
		let alert = NSAlert()
		alert.messageText = Strings.window.saveChangesQuestion(name: doc.url?.lastPathComponent ?? Strings.window.untitled)
		alert.informativeText = Strings.window.changesLostIfNotSaved
		alert.addButton(withTitle: Strings.common.save)
		alert.addButton(withTitle: Strings.common.cancel)
		let dontSave = alert.addButton(withTitle: Strings.window.dontSave)
		dontSave.keyEquivalent = "d"
		dontSave.keyEquivalentModifierMask = .command
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard let self else { return completion(false) }
				switch response {
				case .alertFirstButtonReturn: completion(self.save(doc))
				case .alertThirdButtonReturn:
					doc.discardChanges()
					completion(true)
				default: completion(false)
				}
			}
		}
	}

	/// Asks about each edited file no other window shows, true when the window may close.
	func confirmClose(_ completion: @escaping (Bool) -> Void) {
		let editors = panes.map(\.editor)
		confirmEach(documents.filter { needsConfirm($0, closing: editors) }[...], completion)
	}

	/// Asks about every edited file of the window (quitting).
	func confirmEdited(_ completion: @escaping (Bool) -> Void) {
		confirmEach(documents.filter(\.isEdited)[...], completion)
	}

	private func confirmEach(_ docs: ArraySlice<FileDocument>, _ completion: @escaping (Bool) -> Void) {
		guard let doc = docs.first else { return completion(true) }
		confirmSave(doc) { [weak self] ok in
			guard ok, let self else { return completion(false) }
			confirmEach(docs.dropFirst(), completion)
		}
	}

	func windowShouldClose(_ sender: NSWindow) -> Bool {
		let editors = panes.map(\.editor)
		guard documents.contains(where: { needsConfirm($0, closing: editors) }) else { return true }
		confirmClose { [weak self] ok in
			if ok { self?.window.close() }
		}
		return false
	}

	/// Editors of a closed window stop following their files at once (the file may stay open elsewhere).
	func windowWillClose(_ notification: Notification) {
		for pane in panes {
			pane.document.text.detach(pane.editor)
			project?.remoteFiles.closed(pane.document)
		}
		NotificationCenter.default.post(name: .fileTabsDidChange, object: nil)
		project?.languageServers.scheduleSync()
	}
}

// MARK: Toolbar

extension DocumentWindow {
	static let maxTitleWidth: CGFloat = 220
	/// The window buttons and the sidebar button.
	static let toolbarWidthBesideSpace: CGFloat = 146
	static let findItem = NSToolbarItem.Identifier("find")
	static let sidebarSpaceItem = NSToolbarItem.Identifier("sidebarSpace")
	static let titleItem = NSToolbarItem.Identifier("title")
	static let sidebarItem = NSToolbarItem.Identifier("sidebar")
	static let rightPanelItem = NSToolbarItem.Identifier("rightPanel")
	static let rightSeparatorItem = NSToolbarItem.Identifier("rightPanelSeparator")
	static let renameProjectItem = NSToolbarItem.Identifier("renameProject")

	func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
		project == nil ? [.flexibleSpace, Self.findItem]
			: [Self.sidebarSpaceItem, Self.sidebarItem, .sidebarTrackingSeparator,
			   Self.titleItem, Self.renameProjectItem, .space, Self.backItem, Self.forwardItem, Self.branchItem, .flexibleSpace,
			   Self.runItem, Self.testsItem, Self.pullItem, Self.pushItem, Self.commitItem, Self.findItem,
			   Self.rightSeparatorItem, .flexibleSpace, Self.rightPanelItem]
	}

	func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
		toolbarDefaultItemIdentifiers(toolbar) + (project == nil ? [] : [Self.fetchItem, Self.formatItem])
	}

	/// What holds the toolbar together with the panels below it.
	func toolbarImmovableItemIdentifiers(_ toolbar: NSToolbar) -> Set<NSToolbarItem.Identifier> {
		[Self.sidebarSpaceItem, Self.sidebarItem, .sidebarTrackingSeparator, Self.titleItem, Self.rightSeparatorItem, Self.rightPanelItem]
	}

	func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
		if id == Self.sidebarItem {
			let (item, button) = Self.panelItem(id, "sidebar.left", Strings.menu.showSidebar)
			button.target = projectSplit
			button.action = #selector(NSSplitViewController.toggleSidebar(_:))
			sidebarButton = button
			updatePanelButtons()
			return item
		}
		if id == Self.rightPanelItem {
			let (item, button) = Self.panelItem(id, "sidebar.right", Strings.panel.rightPanel)
			button.target = self
			button.action = #selector(toggleRightPanel(_:))
			rightPanelButton = button
			updatePanelButtons()
			return item
		}
		if id == Self.rightSeparatorItem, let split = panelSplitViews.first {
			// The system's inspector separator follows only an inspector item.
			return NSTrackingSeparatorToolbarItem(identifier: id, splitView: split, dividerIndex: 1)
		}
		if id == Self.sidebarSpaceItem {
			updateSidebarSpace()
			sidebarSpaceWidth.isActive = true
			let item = NSToolbarItem(itemIdentifier: id)
			item.view = sidebarSpace
			item.isBordered = false
			return item
		}
		if id == Self.titleItem {
			titleLabel.font = .titleBarFont(ofSize: 15)
			titleLabel.lineBreakMode = .byTruncatingMiddle
			titleLabel.alignment = .center
			titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
			titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
			updateTitleWidth()
			titleWidth.isActive = true
			let item = NSToolbarItem(itemIdentifier: id)
			item.view = titleLabel
			item.isBordered = false
			item.visibilityPriority = .high
			return item
		}
		if id == Self.renameProjectItem {
			let item = NSToolbarItem(itemIdentifier: id)
			item.label = Strings.window.renameProject
			item.toolTip = Strings.window.renameProject
			item.image = NSImage(systemSymbolName: "pencil", accessibilityDescription: Strings.window.renameProject)
			item.action = #selector(renameProject(_:))
			item.target = self
			item.isBordered = true
			return item
		}
		if id == Self.branchItem { return branchToolbarItem() }
		guard id == Self.findItem else { return actionItem(id) }
		let item = NSToolbarItem(itemIdentifier: id)
		item.label = Strings.common.find
		item.toolTip = Strings.common.find
		item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: Strings.common.find)
		item.action = #selector(showFind(_:))
		item.target = self
		item.isBordered = true
		return item
	}
}

extension DocumentWindow {
	/// What a click on the button of a side panel does now.
	private static func describe(_ button: NSButton?, _ action: String) {
		button?.toolTip = action
		button?.setAccessibilityLabel(action)
	}

	/// Looks the same with the panel shown and hidden, like the sidebar buttons of the system's applications.
	private static func panelItem(_ id: NSToolbarItem.Identifier, _ symbol: String, _ label: String) -> (NSToolbarItem, NSButton) {
		let button = NSButton(image: NSImage.symbol(symbol, label), target: nil, action: nil)
		button.bezelStyle = .toolbar
		button.setButtonType(.momentaryPushIn)
		let item = NSToolbarItem(itemIdentifier: id)
		item.label = label
		item.view = button
		return (item, button)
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
