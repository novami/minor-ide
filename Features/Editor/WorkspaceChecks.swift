#if DEBUG
import AppKit

/// Checks of the window for `--snapshot`.
extension WorkspaceWindow {
	var shownSections: [Int] { [bottomPanel?.selected ?? -1, rightPanel?.selected ?? -1] }

	/// Snapshot check: a click on the Terminal section puts the focus into the terminal.
	func checkTerminalFocus() {
		guard let bottomPanel else { return }
		panels?.bottom.isCollapsed = false
		for section in [PanelView.problemsSection, PanelView.terminalSection] {
			window.makeFirstResponder(current?.find.editor)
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
}
#endif
