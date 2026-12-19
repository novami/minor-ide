import AppKit

/// The preview of one change in the Git section: the committed text left, the file itself
/// right in an editor, and between them a check box per changed place for the next commit.
/// What is typed is saved after a short pause, then `onSaved` asks for the new differences.
@MainActor
final class CommitDiffView: NSView {
	let change: GitChange
	var onToggle: ((PartialStage.Region) -> Void)?
	var onSaved: (() -> Void)?
	/// Moves the preview into a window of its own, nil hides the button (it already is in one).
	var onPopOut: (() -> Void)? {
		didSet { popOutButton.isHidden = onPopOut == nil }
	}
	/// The document of the file, nil for a deleted one.
	private(set) var document: FileDocument?
	private let left = EditorView(text: "")
	private let right: EditorView
	private let leftScroll: NSScrollView
	private let rightScroll: NSScrollView
	private let gutter = CheckColumn()
	private let previousButton = NSButton()
	private let nextButton = NSButton()
	private let popOutButton = NSButton()
	private var regions: [PartialStage.Region] = []
	private var checks: [NSButton] = []
	private var baseText: String?
	private var syncing = false
	private var edits = 0
	private var closed = false

	init(change: GitChange, file: URL) {
		self.change = change
		document = change.kind == .deleted ? nil : try? FileDocument.load(file)
		right = document.map { EditorView(document: $0.text) } ?? EditorView(text: "")
		leftScroll = DocumentWindow.makeScrollView(for: left)
		rightScroll = DocumentWindow.makeScrollView(for: right)
		super.init(frame: .zero)
		left.document.isReadOnly = true
		left.language = right.language ?? Languages.language(forPath: file.path)
		if document == nil { right.document.isReadOnly = true }
		left.setAccessibilityLabel(Strings.git.committed)
		right.setAccessibilityLabel(Strings.git.working)
		let oldLabel = NSTextField(labelWithString: Strings.git.committed)
		let newLabel = NSTextField(labelWithString: Strings.git.working)
		for label in [oldLabel, newLabel] {
			label.font = .systemFont(ofSize: 11)
			label.textColor = .secondaryLabelColor
		}
		for (button, symbol, title, action) in [
			(previousButton, "chevron.up", Strings.git.previousChange, #selector(goPrevious(_:))),
			(nextButton, "chevron.down", Strings.git.nextChange, #selector(goNext(_:))),
			(popOutButton, "arrow.up.left.and.arrow.down.right", Strings.git.openInWindow, #selector(popOut(_:))),
		] {
			button.image = NSImage.symbol(symbol, title)
			button.isBordered = false
			button.imageScaling = .scaleProportionallyDown
			button.contentTintColor = .secondaryLabelColor
			button.toolTip = title
			button.target = self
			button.action = action
			button.setAccessibilityLabel(title)
		}
		popOutButton.isHidden = true
		let bar = NSStackView(views: [previousButton, nextButton, popOutButton])
		bar.spacing = 4
		for view in [bar, oldLabel, newLabel, leftScroll, gutter, rightScroll] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			addSubview(view)
		}
		gutter.clipsToBounds = true
		NSLayoutConstraint.activate([
			bar.topAnchor.constraint(equalTo: topAnchor),
			bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
			bar.heightAnchor.constraint(equalToConstant: 20),
			oldLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
			oldLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
			newLabel.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
			newLabel.trailingAnchor.constraint(lessThanOrEqualTo: bar.leadingAnchor, constant: -8),
			newLabel.leadingAnchor.constraint(equalTo: rightScroll.leadingAnchor, constant: 4),
			leftScroll.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 4),
			leftScroll.leadingAnchor.constraint(equalTo: leadingAnchor),
			leftScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
			gutter.topAnchor.constraint(equalTo: leftScroll.topAnchor),
			gutter.bottomAnchor.constraint(equalTo: bottomAnchor),
			gutter.leadingAnchor.constraint(equalTo: leftScroll.trailingAnchor),
			gutter.widthAnchor.constraint(equalToConstant: 24),
			rightScroll.topAnchor.constraint(equalTo: leftScroll.topAnchor),
			rightScroll.bottomAnchor.constraint(equalTo: bottomAnchor),
			rightScroll.leadingAnchor.constraint(equalTo: gutter.trailingAnchor),
			rightScroll.trailingAnchor.constraint(equalTo: trailingAnchor),
			leftScroll.widthAnchor.constraint(equalTo: rightScroll.widthAnchor),
		])
		for scroll in [leftScroll, rightScroll] {
			scroll.contentView.postsBoundsChangedNotifications = true
			NotificationCenter.default.addObserver(self, selector: #selector(scrolled(_:)),
			                                       name: NSView.boundsDidChangeNotification, object: scroll.contentView)
		}
		if let document {
			NotificationCenter.default.addObserver(self, selector: #selector(textChanged(_:)),
			                                       name: FileDocument.textDidChange, object: document)
		}
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	deinit { NotificationCenter.default.removeObserver(self) }

	/// True while the keyboard is in the file.
	var isEditing: Bool { window?.firstResponder === right }

	/// Saves and lets go of the document. False when it could not be saved.
	func close() -> Bool {
		closed = true
		let saved = save()
		right.document.detach(right)
		left.document.detach(left)
		removeFromSuperview()
		return saved
	}

	private func save() -> Bool {
		guard let document, document.isEdited else { return true }
		return document.autoSave()
	}

	@objc private func textChanged(_ note: Notification) {
		edits += 1
		let edit = edits
		DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
			guard let self, edit == edits, !closed else { return }
			// Only what is typed here is saved here, a file edited elsewhere keeps its own rules.
			// Unsaved text no longer matches the lines of the check boxes.
			if isEditing, !save() { gutter.isHidden = true } else { onSaved?() }
		}
	}

	/// Shows the differences. `selectable` hides the check boxes when nothing can be chosen.
	func show(_ stage: PartialStage, selectable: Bool) {
		let base = stage.base.reduce(into: Data()) { $0.append($1) }
		let text = TextFile.load(base).text
		if text != baseText {
			baseText = text
			left.document.isReadOnly = false
			left.replace(0..<left.rope.byteCount, with: text)
			left.document.isReadOnly = true
			left.setSelections(SelectionSet(caret: 0))
			DispatchQueue.main.async { [weak self] in self?.showFirstChange() }
		}
		regions = stage.regions
		left.changeBands = bands(left, \.base, .systemRed)
		right.changeBands = bands(right, \.working, .systemGreen)
		gutter.isHidden = !selectable || document?.isEdited == true
		while checks.count > regions.count { checks.removeLast().removeFromSuperview() }
		while checks.count < regions.count {
			let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(toggled(_:)))
			check.allowsMixedState = true
			check.controlSize = .small
			check.tag = checks.count
			gutter.addSubview(check)
			checks.append(check)
		}
		for (check, region) in zip(checks, regions) {
			check.state = switch region.state {
			case .none: .off
			case .partial: .mixed
			case .full: .on
			}
			check.setAccessibilityLabel(Strings.git.inCommit(name: change.path + ":" + String(region.working.lowerBound + 1)))
		}
		placeChecks()
		updateNavigation()
	}

	private func bands(_ editor: EditorView, _ side: KeyPath<PartialStage.Region, Range<Int>>,
	                   _ color: NSColor) -> [(lines: Range<Int>, color: NSColor)] {
		regions.map { region in
			let lines = region[keyPath: side]
			let count = editor.rope.lineCount
			return (min(lines.lowerBound, count)..<min(lines.upperBound, count), color.withAlphaComponent(0.18))
		}
	}

	@objc private func toggled(_ sender: NSButton) {
		guard regions.indices.contains(sender.tag) else { return }
		sender.isEnabled = false
		onToggle?(regions[sender.tag])
		DispatchQueue.main.asyncAfter(deadline: .now() + 1) { sender.isEnabled = true }
	}

	/// A file shown for the first time stands at its first change, the lines beside their
	/// numbers, not under them.
	private func showFirstChange() {
		layoutSubtreeIfNeeded()
		syncing = true
		defer { syncing = false }
		for (scroll, editor, lines) in [(leftScroll, left, regions.first?.base), (rightScroll, right, regions.first?.working)] {
			let clip = scroll.contentView
			let line = max(0, min((lines?.lowerBound ?? 0) - 2, editor.rope.lineCount - 1))
			let bottom = max(0, editor.frame.height - clip.bounds.height)
			clip.scroll(to: NSPoint(x: -clip.contentInsets.left, y: min(editor.y(ofLine: line), bottom)))
			scroll.reflectScrolledClipView(clip)
		}
		placeChecks()
		updateNavigation()
	}

	override func layout() {
		super.layout()
		placeChecks()
		updateNavigation()
	}

	private func placeChecks() {
		for (check, region) in zip(checks, regions) {
			let line = min(region.working.lowerBound, right.rope.lineCount - 1)
			let y = gutter.convert(NSPoint(x: 0, y: right.y(ofLine: max(0, line))), from: right).y
			check.sizeToFit()
			check.setFrameOrigin(NSPoint(x: 4, y: y + (right.lineHeight - check.frame.height) / 2))
		}
	}

	/// The line under the top of the view (the changes stand two lines below the top they are jumped to).
	private var reference: Int { right.line(atY: max(0, rightScroll.contentView.bounds.minY)) + 2 }

	/// The buttons that jump to another change are off where they would not move the view.
	private func updateNavigation() {
		let clip = rightScroll.contentView
		let y = max(0, clip.bounds.minY)
		let bottom = max(0, right.frame.height - clip.bounds.height)
		let line = reference
		previousButton.isEnabled = y > 0.5 && regions.contains { $0.working.lowerBound < line }
		nextButton.isEnabled = y < bottom - 0.5 && regions.contains { $0.working.lowerBound > line }
	}

	@objc private func goPrevious(_ sender: Any?) {
		let line = reference
		go(to: regions.last { $0.working.lowerBound < line })
	}

	@objc private func goNext(_ sender: Any?) {
		let line = reference
		go(to: regions.first { $0.working.lowerBound > line })
	}

	@objc private func popOut(_ sender: Any?) { onPopOut?() }

	private func go(to region: PartialStage.Region?) {
		guard let region else { return }
		let clip = rightScroll.contentView
		let line = max(0, min(region.working.lowerBound - 2, right.rope.lineCount - 1))
		let bottom = max(0, right.frame.height - clip.bounds.height)
		clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(right.y(ofLine: line), bottom)))
		rightScroll.reflectScrolledClipView(clip)
	}

	/// The other side follows: the same line in unchanged text, the same place in a change.
	@objc private func scrolled(_ note: Notification) {
		guard !syncing, let clip = note.object as? NSClipView else { return }
		syncing = true
		defer { syncing = false }
		let fromLeft = clip === leftScroll.contentView
		let source = fromLeft ? left : right, target = fromLeft ? right : left
		let top = max(0, clip.bounds.minY)
		let line = source.line(atY: top)
		var other = line
		for region in regions {
			let from = fromLeft ? region.base : region.working, to = fromLeft ? region.working : region.base
			if line < from.lowerBound { break }
			if line < from.upperBound {
				other = to.lowerBound + min(line - from.lowerBound, to.count)
				break
			}
			other = line + to.upperBound - from.upperBound
		}
		let targetClip = (fromLeft ? rightScroll : leftScroll).contentView
		let y = target.y(ofLine: max(0, min(other, target.rope.lineCount - 1))) + top - source.y(ofLine: line)
		let height = max(0, target.frame.height - targetClip.bounds.height)
		targetClip.scroll(to: NSPoint(x: targetClip.bounds.minX, y: top == 0 ? clip.bounds.minY : min(max(0, y), height)))
		targetClip.superview.flatMap { $0 as? NSScrollView }?.reflectScrolledClipView(targetClip)
		placeChecks()
		updateNavigation()
	}
}

private final class CheckColumn: NSView {
	override var isFlipped: Bool { true }
}
