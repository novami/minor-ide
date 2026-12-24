import AppKit

/// File › Scratch Files: a new one of a language, then those kept, the latest first.
@MainActor
final class ScratchMenu: NSMenu, NSMenuDelegate {
	private weak var target: AppDelegate?

	nonisolated init(target: AppDelegate) {
		self.target = target
		super.init(title: Strings.menu.scratchFiles)
	}

	@available(*, unavailable)
	required nonisolated init(coder: NSCoder) { fatalError("not supported") }

	override nonisolated init(title: String) { super.init(title: title) }

	func menuNeedsUpdate(_ menu: NSMenu) {
		removeAllItems()
		let new = item(Strings.menu.newScratchFile, nil)
		new.submenu = NSMenu()
		for (at, kind) in ScratchFiles.kinds.enumerated() {
			new.menuOrEmpty.item(kind.name, #selector(AppDelegate.newScratchFile(_:)), target: target).tag = at
		}
		let files = ScratchFiles.all
		guard !files.isEmpty else { return }
		addItem(.separator())
		for url in files.prefix(30) { item(url.lastPathComponent, #selector(AppDelegate.openScratchFile(_:)), target: target).representedObject = url }
		addItem(.separator())
		item(Strings.menu.showScratchFiles, #selector(AppDelegate.showScratchFiles(_:)), target: target)
	}

	/// No item has a shortcut, so key events need not fill the menu.
	func menuHasKeyEquivalent(_ menu: NSMenu, for event: NSEvent, target: AutoreleasingUnsafeMutablePointer<AnyObject?>,
	                          action: UnsafeMutablePointer<Selector?>) -> Bool {
		false
	}
}

extension AppDelegate {
	/// Opened as a tab of the project in front, so that its PHP or Go can run it.
	private func openScratch(_ url: URL) {
		let front = NSApp.orderedWindows.lazy.compactMap { $0.delegate as? DocumentWindow }.first
		open(url, from: front?.project)
	}

	@objc func newScratchFile(_ sender: NSMenuItem) {
		guard ScratchFiles.kinds.indices.contains(sender.tag) else { return }
		let kind = ScratchFiles.kinds[sender.tag]
		do {
			openScratch(try ScratchFiles.make(ending: kind.ending, text: kind.text))
		} catch {
			NSAlert(error: error).runModal()
		}
	}

	@objc func openScratchFile(_ sender: NSMenuItem) {
		if let url = sender.representedObject as? URL { openScratch(url) }
	}

	@objc func showScratchFiles(_ sender: Any?) { NSWorkspace.shared.activateFileViewerSelecting([ScratchFiles.folder]) }
}
