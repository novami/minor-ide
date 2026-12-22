import AppKit

/// The buttons over the editor of a project window: Back and Forward, the Git branch, then
/// running, Git and formatting.
extension DocumentWindow: NSToolbarItemValidation {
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

	func actionItem(_ id: NSToolbarItem.Identifier) -> NSToolbarItem? {
		let (label, symbol, action): (String, String, Selector) = switch id {
		case Self.backItem: (Strings.menu.back, "chevron.left", #selector(navigateBack(_:)))
		case Self.forwardItem: (Strings.menu.forward, "chevron.right", #selector(navigateForward(_:)))
		case Self.runItem: (Strings.run.runFile, "play", #selector(runFile(_:)))
		case Self.testsItem: (Strings.run.runTests, "checkmark.diamond", #selector(runTests(_:)))
		case Self.fetchItem: (Strings.git.fetch, MenuIcons.fetch, #selector(gitFetch(_:)))
		case Self.pullItem: (Strings.git.pull, "arrow.down.to.line", #selector(gitPull(_:)))
		case Self.pushItem: (Strings.git.push, "arrow.up.to.line", #selector(gitPush(_:)))
		case Self.commitItem: (Strings.git.commit, "checkmark.circle", #selector(showGitChanges(_:)))
		case Self.formatItem: (Strings.menu.formatCode, MenuIcons.formatCode, #selector(formatCode(_:)))
		default: ("", "", #selector(showFind(_:)))
		}
		guard !label.isEmpty else { return nil }
		let item = NSToolbarItem(itemIdentifier: id)
		item.label = label
		item.toolTip = label
		item.image = MenuIcons.image(symbol)
		item.action = action
		item.target = self
		item.isBordered = true
		return item
	}

	func branchToolbarItem() -> NSToolbarItem {
		branchButton.bezelStyle = .toolbar
		branchButton.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: nil)
		branchButton.imagePosition = .imageLeading
		branchButton.lineBreakMode = .byTruncatingMiddle
		branchButton.widthAnchor.constraint(lessThanOrEqualToConstant: 260).isActive = true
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
		branchButton.title = head.label + "  ▾"
		let description = switch head {
		case .branch(let name): Strings.statusBar.gitBranch(branch: name)
		case .detached(let hash): Strings.statusBar.detachedHead(commit: hash)
		}
		item.toolTip = description
		branchButton.toolTip = description
		branchButton.setAccessibilityLabel(description)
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

	@objc private func branchClicked(_ sender: NSButton) { showBranches(from: sender) }

	func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
		guard let action = item.action else { return true }
		// The commit button shows the Git panel, which needs a repository here.
		if item.itemIdentifier == Self.commitItem { return project?.gitHead != nil }
		return validateMenuItem(NSMenuItem(title: "", action: action, keyEquivalent: ""))
	}
}
