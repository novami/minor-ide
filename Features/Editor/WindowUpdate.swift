import AppKit
import MinorUpdater

/// The offer of a newer version: a button in the toolbar, after a week without the update a bar over the editor.
extension WorkspaceWindow {
	static let updateItem = NSToolbarItem.Identifier("update")

	func observeUpdate() {
		NotificationCenter.default.addObserver(self, selector: #selector(updateOffered), name: AppUpdates.didChange, object: nil)
		updateOffered()
	}

	@objc private func updateOffered() {
		let updater = AppUpdates.updater
		if let waiting = updater.waiting, updater.showsReminder {
			// Told once a day to VoiceOver, not at every check.
			let text = Strings.updates.reminder(version: waiting.version.description, days: waiting.days)
			if updateBanner.isHidden || updateBanner.message != text {
				var choices: [(String, () -> Void, Bool)] = [(Strings.updates.restartAndUpdate, { AppUpdates.restart() }, false)]
				if let page = waiting.page { choices.append((Strings.updates.whatsNew, { NSWorkspace.shared.open(page) }, false)) }
				choices.append((Strings.updates.remindTomorrow, { updater.closeReminder() }, true))
				updateBanner.show(text, choices)
			}
			showUpdateButton(nil)
		} else {
			updateBanner.isHidden = true
			showUpdateButton(updater.waiting)
		}
	}

	/// The item is there only with an update.
	private func showUpdateButton(_ waiting: WaitingUpdate?) {
		guard let toolbar = window.toolbar else { return }
		let index = toolbar.items.firstIndex { $0.itemIdentifier == Self.updateItem }
		guard let waiting else {
			if let index {
				withoutSaving(toolbar) { $0.removeItem(at: index) }
				updateBranchButton() // has the space back
			}
			return
		}
		updateButton.title = "MinorIDE \(waiting.version)"
		updateButton.bezelColor = waiting.isOverdue ? .systemOrange : .controlAccentColor
		let description = Strings.updates.offer(version: waiting.version.description)
		updateButton.toolTip = description
		updateButton.setAccessibilityLabel(description)
		if index == nil {
			// Before the buttons on the right of the editor.
			let place = toolbar.items.firstIndex { $0.itemIdentifier == .flexibleSpace }.map { $0 + 1 }
			withoutSaving(toolbar) { $0.insertItem(withItemIdentifier: Self.updateItem, at: place ?? $0.items.count) }
		}
		updateBranchButton() // has less space now
	}

	/// A saved arrangement would hide buttons that later versions add to the default one.
	private func withoutSaving(_ toolbar: NSToolbar, _ change: (NSToolbar) -> Void) {
		let saves = toolbar.autosavesConfiguration
		toolbar.autosavesConfiguration = false
		change(toolbar)
		toolbar.autosavesConfiguration = saves
	}

	func updateToolbarItem() -> NSToolbarItem {
		updateButton.bezelStyle = .toolbar
		updateButton.image = NSImage(systemSymbolName: "arrow.down.circle", accessibilityDescription: nil)
		updateButton.imagePosition = .imageLeading
		updateButton.target = self
		updateButton.action = #selector(updateClicked(_:))
		let item = NSToolbarItem(itemIdentifier: Self.updateItem)
		item.label = Strings.updates.title
		item.view = updateButton
		item.visibilityPriority = .high
		return item
	}

	@objc private func updateClicked(_ sender: NSButton) {
		updateMenu().popUp(positioning: nil, at: NSPoint(x: 0, y: sender.isFlipped ? sender.bounds.maxY + 4 : -4), in: sender)
	}

	func updateMenu() -> NSMenu {
		let menu = NSMenu()
		menu.autoenablesItems = false
		guard let waiting = AppUpdates.updater.waiting else { return menu }
		if waiting.installsOnQuit {
			menu.addItem(withTitle: Strings.updates.installsOnQuit, action: nil, keyEquivalent: "").isEnabled = false
			menu.addItem(.separator())
		}
		menu.addItem(withTitle: Strings.updates.restartAndUpdate, action: #selector(restartAndUpdate(_:)), keyEquivalent: "").target = self
		if waiting.page != nil {
			menu.addItem(withTitle: Strings.updates.whatsNew, action: #selector(showWhatsNew(_:)), keyEquivalent: "").target = self
		}
		return menu
	}

	@objc private func restartAndUpdate(_ sender: Any?) { AppUpdates.restart() }
	@objc private func showWhatsNew(_ sender: Any?) { AppUpdates.updater.waiting?.page.map { _ = NSWorkspace.shared.open($0) } }
}
