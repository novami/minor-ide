import AppKit

/// Three scrolling columns, ours, the result and theirs, lined up row by row. A click on the
/// arrow of a conflict asks which side the result takes. Unresolved conflicts stay in the
/// result with their markers.
@MainActor
final class ConflictView: NSView {
	var onChange: (() -> Void)?
	private(set) var choices: [MergeConflicts.Choice]
	private let segments: [MergeConflicts.Segment]
	private let scrolls = [FilledScrollView(), FilledScrollView(), FilledScrollView()]
	private let texts: [BandTextView]
	private let gutters = [ChangeGutter(), ChangeGutter()]
	private var conflictRows: [Int] = []
	private var syncing = false
	private var menuConflict = 0

	init(segments: [MergeConflicts.Segment], oursLabel: String, theirsLabel: String) {
		self.segments = segments
		choices = segments.compactMap { if case .conflict = $0 { MergeConflicts.Choice.unresolved } else { nil } }
		texts = scrolls.map { SideBySideView.makeColumn($0) }
		super.init(frame: .zero)
		let titles = [oursLabel, Strings.conflict.result, theirsLabel]
		let labels = titles.map { title -> NSTextField in
			let label = NSTextField(labelWithString: title)
			label.font = .systemFont(ofSize: 11)
			label.textColor = .secondaryLabelColor
			label.lineBreakMode = .byTruncatingMiddle
			return label
		}
		for (text, title) in zip(texts, titles) { text.setAccessibilityLabel(title) }
		scrolls[0].hasVerticalScroller = false
		scrolls[2].hasVerticalScroller = false
		for (index, gutter) in gutters.enumerated() {
			gutter.lineHeight = SideBySideView.lineHeight
			gutter.symbol = { [weak self] in self?.choices[$0] == .unresolved ? (index == 0 ? "arrow.right" : "arrow.left") : "checkmark.circle" }
			gutter.onClick = { [weak self] in self?.showMenu(conflict: $0, from: gutter) }
			gutter.toolTip = Strings.conflict.chooseSide
		}
		let columns: [NSView] = [scrolls[0], gutters[0], scrolls[1], gutters[1], scrolls[2]]
		for view in labels + columns {
			view.translatesAutoresizingMaskIntoConstraints = false
			addSubview(view)
		}
		var constraints = [
			scrolls[0].leadingAnchor.constraint(equalTo: leadingAnchor),
			gutters[0].leadingAnchor.constraint(equalTo: scrolls[0].trailingAnchor),
			scrolls[1].leadingAnchor.constraint(equalTo: gutters[0].trailingAnchor),
			gutters[1].leadingAnchor.constraint(equalTo: scrolls[1].trailingAnchor),
			scrolls[2].leadingAnchor.constraint(equalTo: gutters[1].trailingAnchor),
			scrolls[2].trailingAnchor.constraint(equalTo: trailingAnchor),
			gutters[0].widthAnchor.constraint(equalToConstant: 28),
			gutters[1].widthAnchor.constraint(equalToConstant: 28),
			scrolls[1].widthAnchor.constraint(equalTo: scrolls[0].widthAnchor),
			scrolls[2].widthAnchor.constraint(equalTo: scrolls[0].widthAnchor)
		]
		for (label, scroll) in zip(labels, scrolls) {
			constraints += [label.topAnchor.constraint(equalTo: topAnchor, constant: 4),
			                label.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 8),
			                label.trailingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: -8),
			                scroll.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 4),
			                scroll.bottomAnchor.constraint(equalTo: bottomAnchor)]
		}
		for gutter in gutters {
			constraints += [gutter.topAnchor.constraint(equalTo: scrolls[0].topAnchor), gutter.bottomAnchor.constraint(equalTo: bottomAnchor)]
		}
		NSLayoutConstraint.activate(constraints)
		for scroll in scrolls {
			scroll.contentView.postsBoundsChangedNotifications = true
			NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)),
			                                       name: NSView.boundsDidChangeNotification, object: scroll.contentView)
		}
		rebuild()
	}

	required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

	deinit { NotificationCenter.default.removeObserver(self) }

	var unresolvedCount: Int { choices.filter { $0 == .unresolved }.count }

	/// The text with the choices made.
	var resultText: String { MergeConflicts.result(segments, choices).joined(separator: "\n") }

	@objc private func scrolled(_ note: Notification) {
		guard !syncing, let clip = note.object as? NSClipView else { return }
		syncing = true
		defer { syncing = false }
		for scroll in scrolls where scroll.contentView !== clip {
			scroll.contentView.scroll(to: clip.bounds.origin)
			scroll.reflectScrolledClipView(scroll.contentView)
		}
		gutters.forEach { $0.scrollY = clip.bounds.minY }
	}

	private func rebuild() {
		let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
		let style = NSMutableParagraphStyle()
		style.minimumLineHeight = SideBySideView.lineHeight
		style.maximumLineHeight = SideBySideView.lineHeight
		let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor, .paragraphStyle: style]
		let gap = NSColor.secondaryLabelColor.withAlphaComponent(0.08)
		var lines: [[String?]] = [[], [], []]
		var bands: [[NSColor?]] = [[], [], []]
		conflictRows = []
		var index = 0
		for segment in segments {
			switch segment {
			case .text(let text):
				for line in text { for column in 0..<3 { lines[column].append(line); bands[column].append(nil) } }
			case .conflict(let conflict):
				let result = MergeConflicts.lines(of: conflict, choices[index])
				let resolved = choices[index] != .unresolved
				conflictRows.append(lines[0].count)
				for row in 0..<max(conflict.ours.count, conflict.theirs.count, result.count) {
					let sides = [row < conflict.ours.count ? conflict.ours[row] : nil,
					             row < result.count ? result[row] : nil,
					             row < conflict.theirs.count ? conflict.theirs[row] : nil]
					let colors: [NSColor] = [.systemBlue, resolved ? .systemGreen : .systemRed, .systemOrange]
					for column in 0..<3 {
						lines[column].append(sides[column])
						bands[column].append(sides[column] == nil ? gap : colors[column].withAlphaComponent(0.18))
					}
				}
				index += 1
			}
		}
		for column in 0..<3 {
			let joined = lines[column].map { $0 ?? "" }.joined(separator: "\n")
			texts[column].textStorage?.setAttributedString(NSAttributedString(string: joined, attributes: attributes))
			texts[column].bands = bands[column]
			texts[column].needsDisplay = true
		}
		let arrows = conflictRows.indices.map { ($0, SideBySideView.inset + CGFloat(conflictRows[$0]) * SideBySideView.lineHeight) }
		for gutter in gutters {
			gutter.arrows = arrows
			gutter.needsDisplay = true
		}
	}

	private func showMenu(conflict: Int, from gutter: NSView) {
		menuConflict = conflict
		let menu = NSMenu()
		menu.autoenablesItems = false
		let entries: [(String, MergeConflicts.Choice)] = [
			(Strings.conflict.takeOurs, .ours), (Strings.conflict.takeTheirs, .theirs),
			(Strings.conflict.takeBothOursFirst, .oursThenTheirs), (Strings.conflict.takeBothTheirsFirst, .theirsThenOurs)
		]
		for (index, entry) in entries.enumerated() {
			let item = menu.addItem(withTitle: entry.0, action: #selector(pick(_:)), keyEquivalent: "")
			item.target = self
			item.tag = index
			item.state = choices[conflict] == entry.1 ? .on : .off
		}
		menu.addItem(.separator())
		let undo = menu.addItem(withTitle: Strings.conflict.undoChoice, action: #selector(pick(_:)), keyEquivalent: "")
		undo.target = self
		undo.tag = entries.count
		undo.isEnabled = choices[conflict] != .unresolved
		if let event = NSApp.currentEvent { NSMenu.popUpContextMenu(menu, with: event, for: gutter) }
	}

	@objc private func pick(_ sender: NSMenuItem) {
		let all: [MergeConflicts.Choice] = [.ours, .theirs, .oursThenTheirs, .theirsThenOurs, .unresolved]
		guard all.indices.contains(sender.tag), choices.indices.contains(menuConflict) else { return }
		choices[menuConflict] = all[sender.tag]
		let origin = scrolls[1].contentView.bounds.origin
		rebuild()
		scrolls[1].contentView.scroll(to: origin)
		scrolls[1].reflectScrolledClipView(scrolls[1].contentView)
		onChange?()
	}

	/// Scrolls to the next or previous conflict that is not resolved yet, wrapping around.
	func goToConflict(forward: Bool) {
		let open = conflictRows.indices.filter { choices[$0] == .unresolved }
		guard !open.isEmpty else { return }
		let margin: CGFloat = 3
		let top = scrolls[1].contentView.bounds.minY + margin * SideBySideView.lineHeight
		func y(_ index: Int) -> CGFloat { SideBySideView.inset + CGFloat(conflictRows[index]) * SideBySideView.lineHeight }
		let target = forward ? (open.first { y($0) > top + 1 } ?? open[0]) : (open.last { y($0) < top - 1 } ?? open[open.count - 1])
		scrolls[1].contentView.scroll(to: NSPoint(x: 0, y: max(0, y(target) - margin * SideBySideView.lineHeight)))
		scrolls[1].reflectScrolledClipView(scrolls[1].contentView)
	}
}

/// Resolves the conflicts of one file. "Resolve and Stage" hands the result over.
@MainActor
final class ConflictWindow: NSObject, NSWindowDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	private let view: ConflictView
	private let status = NSTextField(labelWithString: "")
	private let resolveButton = NSButton()
	private let onResolve: (String) -> Bool

	/// `onResolve` gets the finished text and says whether it was taken (the window closes then).
	init(name: String, segments: [MergeConflicts.Segment], onResolve: @escaping (String) -> Bool) {
		self.onResolve = onResolve
		var labels = [Strings.conflict.ours, Strings.conflict.theirs]
		if let first = segments.compactMap({ segment -> MergeConflicts.Conflict? in if case .conflict(let c) = segment { c } else { nil } }).first {
			func label(_ marker: String) -> String { marker.dropFirst(7).trimmingCharacters(in: .whitespaces) }
			if !label(first.oursMarker).isEmpty { labels[0] += " (\(label(first.oursMarker)))" }
			if !label(first.theirsMarker).isEmpty { labels[1] += " (\(label(first.theirsMarker)))" }
		}
		view = ConflictView(segments: segments, oursLabel: labels[0], theirsLabel: labels[1])
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 720),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		super.init()
		window.title = name
		window.subtitle = Strings.conflict.title
		window.isReleasedWhenClosed = false
		status.textColor = .secondaryLabelColor
		resolveButton.title = Strings.conflict.resolveAndStage
		resolveButton.bezelStyle = .push
		resolveButton.keyEquivalent = "\r"
		resolveButton.target = self
		resolveButton.action = #selector(resolve(_:))
		let bar = NSView()
		let content = NSView()
		for item in [view, bar] as [NSView] {
			item.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(item)
		}
		for item in [status, resolveButton] as [NSView] {
			item.translatesAutoresizingMaskIntoConstraints = false
			bar.addSubview(item)
		}
		NSLayoutConstraint.activate([
			view.topAnchor.constraint(equalTo: content.topAnchor),
			view.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			view.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			bar.topAnchor.constraint(equalTo: view.bottomAnchor),
			bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			bar.bottomAnchor.constraint(equalTo: content.bottomAnchor),
			bar.heightAnchor.constraint(equalToConstant: 48),
			status.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 12),
			status.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
			resolveButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -16),
			resolveButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
		])
		window.contentView = content
		view.onChange = { [weak self] in self?.refresh() }
		refresh()
		addButtons()
		window.delegate = self
		window.center()
		window.makeKeyAndOrderFront(nil)
	}

	private func refresh() {
		let open = view.unresolvedCount
		status.stringValue = open == 0 ? Strings.conflict.allResolved : Strings.conflict.unresolved(count: open)
		resolveButton.isEnabled = open == 0
	}

	private func addButtons() {
		func button(_ symbol: String, _ title: String, _ action: Selector) -> NSButton {
			let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: title) ?? NSImage(), target: self, action: action)
			button.bezelStyle = .texturedRounded
			button.toolTip = title
			return button
		}
		let stack = NSStackView(views: [button("chevron.up", Strings.compare.previousChange, #selector(previous)),
		                                button("chevron.down", Strings.compare.nextChange, #selector(next))])
		stack.frame.size = stack.fittingSize
		let accessory = NSTitlebarAccessoryViewController()
		accessory.view = stack
		accessory.layoutAttribute = .trailing
		window.addTitlebarAccessoryViewController(accessory)
	}

	@objc private func previous() { view.goToConflict(forward: false) }
	@objc private func next() { view.goToConflict(forward: true) }

	@objc private func resolve(_ sender: Any?) {
		guard view.unresolvedCount == 0 else { return }
		if onResolve(view.resultText) { window.close() }
	}

	func windowWillClose(_ notification: Notification) { onClose?() }
}
