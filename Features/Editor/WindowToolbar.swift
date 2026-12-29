import AppKit

/// The buttons over the editor of a project window: Back and Forward, the Git branch, then
/// running, Git and formatting.
extension WorkspaceWindow: NSToolbarDelegate {
	static let backItem = NSToolbarItem.Identifier("back")
	static let forwardItem = NSToolbarItem.Identifier("forward")
	static let branchItem = NSToolbarItem.Identifier("branch")
	static let runItem = NSToolbarItem.Identifier("run")
	static let testsItem = NSToolbarItem.Identifier("tests")
	static let fetchItem = NSToolbarItem.Identifier("fetch")
	static let pullItem = NSToolbarItem.Identifier("pull")
	static let pushItem = NSToolbarItem.Identifier("push")
	static let commitItem = NSToolbarItem.Identifier("commit")
	static let formatItem = NSToolbarItem.Identifier("format")

	func installToolbar() {
		// Unified toolbar (HIG): sidebar button for projects, file name as the title, Find.
		let toolbar = NSToolbar(identifier: project == nil ? "Editor" : "ProjectEditor")
		toolbar.delegate = self
		toolbar.displayMode = .iconOnly
		toolbar.allowsUserCustomization = project != nil
		toolbar.autosavesConfiguration = project != nil
		window.toolbar = toolbar
		window.toolbarStyle = .unified
	}

	/// Marks the items whose commands the tab in front carries out.
	private static let tabCommand = 1

	private func aim(_ item: NSToolbarItem) {
		item.tag = Self.tabCommand
		item.target = current
	}

	func aimToolbar(at tab: DocumentWindow) {
		for item in window.toolbar?.items ?? [] where item.tag == Self.tabCommand { item.target = tab }
	}

	func actionItem(_ id: NSToolbarItem.Identifier) -> NSToolbarItem? {
		let (label, symbol, action): (String, String, Selector) = switch id {
		case Self.backItem: (Strings.menu.back, "chevron.left", #selector(DocumentWindow.navigateBack(_:)))
		case Self.forwardItem: (Strings.menu.forward, "chevron.right", #selector(DocumentWindow.navigateForward(_:)))
		case Self.runItem: (Strings.run.runFile, "play", #selector(DocumentWindow.runFile(_:)))
		case Self.testsItem: (Strings.run.runTests, "checkmark.diamond", #selector(DocumentWindow.runTests(_:)))
		case Self.fetchItem: (Strings.git.fetch, MenuIcons.fetch, #selector(DocumentWindow.gitFetch(_:)))
		case Self.pullItem: (Strings.git.pull, "arrow.down.to.line", #selector(DocumentWindow.gitPull(_:)))
		case Self.pushItem: (Strings.git.push, "arrow.up.to.line", #selector(DocumentWindow.gitPush(_:)))
		case Self.commitItem: (Strings.git.commit, "checkmark.circle", #selector(DocumentWindow.showGitChanges(_:)))
		case Self.formatItem: (Strings.menu.formatCode, MenuIcons.formatCode, #selector(DocumentWindow.formatCode(_:)))
		default: ("", "", #selector(DocumentWindow.showFind(_:)))
		}
		guard !label.isEmpty else { return nil }
		let item = NSToolbarItem(itemIdentifier: id)
		item.label = label
		item.toolTip = label
		item.image = MenuIcons.image(symbol)
		item.action = action
		aim(item)
		item.isBordered = true
		return item
	}

	func branchToolbarItem() -> NSToolbarItem {
		branchButton.bezelStyle = .toolbar
		branchButton.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
		branchButton.imagePosition = .imageLeading
		branchButton.target = self
		branchButton.action = #selector(branchClicked(_:))
		let item = NSToolbarItem(itemIdentifier: Self.branchItem)
		item.label = Strings.git.branch
		item.view = branchButton
		item.visibilityPriority = .high
		updateBranchButton(item)
		return item
	}

	/// Shows the project's checked-out branch (hidden without one).
	func updateBranchButton(_ item: NSToolbarItem? = nil) {
		let item = item ?? window.toolbar?.items.first { $0.itemIdentifier == Self.branchItem }
		guard let item else { return }
		guard let head = project?.gitHead else {
			item.isHidden = true
			return
		}
		item.isHidden = false
		// The arrow is an image of the title, it is not dimmed with the text of an inactive window.
		let dimmed = window.isKeyWindow ? 0 : 1
		let title = Self.branchTitle(Self.shortened(head.label, to: branchTitleWidth, font: branchButton.font), font: branchButton.font,
		                             arrow: dimmed == 0 ? .labelColor : .secondaryLabelColor)
		if branchButton.title != title.string || branchButton.tag != dimmed {
			branchButton.attributedTitle = title
			branchButton.tag = dimmed
		}
		let description = switch head {
		case .branch(let name): Strings.statusBar.gitBranch(branch: name)
		case .detached(let hash): Strings.statusBar.detachedHead(commit: hash)
		}
		item.toolTip = description
		branchButton.toolTip = description
		branchButton.setAccessibilityLabel(description)
	}

	/// The name and an arrow that says the button opens a menu.
	private static func branchTitle(_ name: String, font: NSFont?, arrow color: NSColor) -> NSAttributedString {
		let font = font ?? .systemFont(ofSize: NSFont.systemFontSize)
		let title = NSMutableAttributedString(string: name + "  ")
		let arrow = NSTextAttachment()
		arrow.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: nil)?
			// An attachment is not tinted like the text, a template symbol would be drawn black.
			.withSymbolConfiguration(.init(pointSize: font.pointSize, weight: .bold).applying(.init(paletteColors: [color])))
		title.append(NSAttributedString(attachment: arrow))
		title.addAttributes([.font: font, .foregroundColor: NSColor.labelColor], range: NSRange(location: 0, length: title.length))
		return title
	}

	/// What the other buttons leave over the editor. The toolbar moves items that do not fit into a menu.
	private var branchTitleWidth: CGFloat {
		// The project's name and Rename, Back, Forward, the actions and the icon and edges of the button itself.
		let added = (window.toolbar?.items.count ?? 0) - toolbarDefaultItemIdentifiers(NSToolbar()).count
		var taken: CGFloat = 474 + 38 * CGFloat(max(0, added)) + min(titleLabel.intrinsicContentSize.width + 12, Self.maxTitleWidth)
		if window.toolbar?.items.contains(where: { $0.itemIdentifier == Self.updateItem }) == true {
			taken += updateButton.intrinsicContentSize.width - 26 // counted above as an ordinary button
		}
		if isSidebarCollapsed { taken += Self.toolbarWidthBesideSpace } // its button stands over the editor
		return min(max(editorWidth - taken, 120), 640)
	}

	/// Cuts the middle out. The button would wrap a long name into two lines instead of truncating it.
	static func shortened(_ name: String, to width: CGFloat, font: NSFont?) -> String {
		let attributes: [NSAttributedString.Key: Any] = [.font: font ?? .systemFont(ofSize: NSFont.systemFontSize)]
		func fits(_ text: String) -> Bool { (text as NSString).size(withAttributes: attributes).width <= width }
		if fits(name) { return name }
		// The largest number of kept characters that fits.
		var low = 2, high = name.count
		while low < high {
			let middle = (low + high + 1) / 2
			if fits(name.prefix((middle + 1) / 2) + "…" + name.suffix(middle / 2)) { low = middle } else { high = middle - 1 }
		}
		return name.prefix((low + 1) / 2) + "…" + name.suffix(low / 2)
	}

	/// Pull and Push carry the number of waiting commits.
	func updateSyncBadges() {
		guard let counts = project?.syncCounts else { return }
		for item in window.toolbar?.items ?? [] {
			let count: Int
			switch item.itemIdentifier {
			case Self.pullItem: count = counts.behind
			case Self.pushItem: count = counts.ahead
			default: continue
			}
			item.badge = count > 0 ? .count(count) : nil
		}
	}

	/// The tests button turns green or red after a run.
	func updateTestsButton() {
		guard let item = window.toolbar?.items.first(where: { $0.itemIdentifier == Self.testsItem }) else { return }
		let passed = project?.testResults.passed
		let symbol = NSImage(systemSymbolName: passed == false ? "xmark.diamond.fill" : "checkmark.diamond",
		                     accessibilityDescription: Strings.run.runTests)
		item.image = passed.flatMap { symbol?.withSymbolConfiguration(.init(paletteColors: [$0 ? .systemGreen : .systemRed])) } ?? symbol
	}

	@objc private func branchClicked(_ sender: NSButton) { current?.showBranches(from: sender) }
	@objc private func rightPanelClicked(_ sender: Any?) { toggle(\.inspector) }

	/// As wide as its text with a margin, up to a limit.
	func updateTitleWidth() {
		let width = max(28, min(ceil(titleLabel.intrinsicContentSize.width) + 12, Self.maxTitleWidth)) // the toolbar centers a narrower item
		if titleWidth.constant != width { titleWidth.constant = width }
	}

	/// The empty item before the sidebar button fills what the window buttons leave of the sidebar,
	/// so the button follows its edge also while the sidebar slides. A flexible space would spread
	/// next to a hidden sidebar.
	func updateSidebarSpace() {
		guard let split = panelSplitViews.first, split.arrangedSubviews.count > 1 else { return }
		let edge = isSidebarCollapsed && animatingPanels == 0 ? 0 : split.arrangedSubviews[1].frame.minX - split.dividerThickness
		let width = max(1, edge - Self.toolbarWidthBesideSpace)
		if sidebarSpaceWidth.constant != width { sidebarSpaceWidth.constant = width }
	}
}

extension WorkspaceWindow {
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
			button.action = #selector(rightPanelClicked(_:))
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
			item.action = #selector(DocumentWindow.renameProject(_:))
			aim(item)
			item.isBordered = true
			return item
		}
		if id == Self.branchItem { return branchToolbarItem() }
		if id == Self.updateItem { return updateToolbarItem() }
		guard id == Self.findItem else { return actionItem(id) }
		let item = NSToolbarItem(itemIdentifier: id)
		item.label = Strings.common.find
		item.toolTip = Strings.common.find
		item.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: Strings.common.find)
		item.action = #selector(DocumentWindow.showFind(_:))
		aim(item)
		item.isBordered = true
		return item
	}
}

extension WorkspaceWindow {
	/// What a click on the button of a side panel does now.
	static func describe(_ button: NSButton?, _ action: String) {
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

/// Items of the toolbar are enabled like the menu items of the same command.
extension DocumentWindow: NSToolbarItemValidation {
	func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
		guard let action = item.action else { return true }
		// The commit button shows the Git panel, which needs a repository here.
		if item.itemIdentifier == WorkspaceWindow.commitItem { return project?.gitHead != nil }
		return validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: ""))
	}
}
