import AppKit

/// The preview of one change in the Git section: the committed text left, the file itself
/// right in an editor, and between them a check box per changed place for the next commit. A place
/// with more lines also has a smaller one for each of them, beside its line.
/// What is typed is saved after a short pause, then `onSaved` asks for the new differences.
@MainActor
final class CommitDiffView: NSView {
	let change: GitChange
	var onToggle: ((PartialStage.Region) -> Void)?
	/// Only these lines of a place are to be in the commit.
	var onChoose: ((PartialStage.Lines, PartialStage.Region) -> Void)?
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
	/// The lines of a region that can be chosen and that are in the commit.
	private struct Choice {
		let region: PartialStage.Region
		let all: PartialStage.Lines
		var chosen: PartialStage.Lines
	}

	private struct Line: Equatable {
		let region: Int
		let isOld: Bool
		let number: Int
	}

	/// By the region, none for one line or one replaced by one.
	private var choices: [Int: Choice] = [:]
	/// Check boxes of the visible lines only, a new file may have thousands.
	private var lineChecks: [NSButton] = []
	private var shownLines: [Line] = []
	/// Where a Shift-click starts.
	private var lastLine: Line?
	/// The last choice is on its way to Git, another one would be lost.
	private var isChoosing = false
	private lazy var gutterWidth = gutter.widthAnchor.constraint(equalToConstant: 24)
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
		left.companion = right
		right.companion = left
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
			gutterWidth,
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
		if regions.map(\.working) != stage.regions.map(\.working) { lastLine = nil }
		if selectable { updateChoices(stage) }
		regions = stage.regions
		alignEnds()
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

	private func updateChoices(_ stage: PartialStage) {
		var made: [Int: Choice] = [:]
		for (index, region) in stage.regions.enumerated() where max(region.base.count, region.working.count) > 1 {
			let known = choices.values.first { $0.region.base == region.base && $0.region.working == region.working }?.chosen
			guard let chosen = stage.chosenLines(region, known: known) else { continue }
			made[index] = Choice(region: region, all: stage.changedLines(region), chosen: chosen)
		}
		choices = made
		isChoosing = false
		gutterWidth.constant = made.isEmpty ? 24 : 60
	}

	private func bands(_ editor: EditorView, _ side: KeyPath<PartialStage.Region, Range<Int>>,
	                   _ color: NSColor) -> [(lines: Range<Int>, color: NSColor)] {
		regions.map { region in
			let lines = region[keyPath: side]
			let count = editor.rope.lineCount
			return (min(lines.lowerBound, count)..<min(lines.upperBound, count), color.withAlphaComponent(0.18))
		}
	}

	/// Shift takes all lines from the last clicked one along.
	@objc private func lineToggled(_ sender: NSButton) {
		guard !isChoosing, shownLines.indices.contains(sender.tag) else { return }
		let line = shownLines[sender.tag]
		guard var choice = choices[line.region] else { return }
		var range = line.number...line.number
		if NSApp.currentEvent?.modifierFlags.contains(.shift) == true, let lastLine, lastLine.region == line.region, lastLine.isOld == line.isOld {
			range = min(line.number, lastLine.number)...max(line.number, lastLine.number)
		}
		let side: WritableKeyPath<PartialStage.Lines, Set<Int>> = line.isOld ? \.removed : \.added
		let lines = choice.all[keyPath: side].filter(range.contains)
		if sender.state == .on { choice.chosen[keyPath: side].formUnion(lines) } else { choice.chosen[keyPath: side].subtract(lines) }
		lastLine = line
		choices[line.region] = choice
		isChoosing = true
		placeLineChecks()
		onChoose?(choice.chosen, choice.region)
		// Nothing came back when the command could not run.
		DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
			guard let self, isChoosing else { return }
			isChoosing = false
			onSaved?()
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
		alignEnds()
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
		alignEnds()
		placeChecks()
		updateNavigation()
	}

	private func placeChecks() {
		for (check, region) in zip(checks, regions) {
			let line = min(region.working.lowerBound, right.rope.lineCount - 1)
			let y = gutter.convert(NSPoint(x: 0, y: right.y(ofLine: max(0, line))), from: right).y
			check.sizeToFit()
			let x = (gutterWidth.constant - check.frame.width) / 2
			check.setFrameOrigin(NSPoint(x: x, y: y + (right.lineHeight - check.frame.height) / 2))
		}
		placeLineChecks()
	}

	/// Removed lines have theirs on the left, added ones on the right.
	private func placeLineChecks() {
		shownLines = []
		var origins: [CGFloat] = []
		for (scroll, editor, isOld) in [(leftScroll, left, true), (rightScroll, right, false)] where !choices.isEmpty {
			let bounds = scroll.contentView.bounds
			let visible = editor.line(atY: max(0, bounds.minY))..<editor.line(atY: max(0, bounds.maxY)) + 1
			for (index, choice) in choices.sorted(by: { $0.key < $1.key }) {
				let lines = isOld ? choice.all.removed : choice.all.added
				let range = (isOld ? choice.region.base : choice.region.working).clamped(to: visible)
				for number in range where lines.contains(number) {
					shownLines.append(Line(region: index, isOld: isOld, number: number))
					origins.append(gutter.convert(NSPoint(x: 0, y: editor.y(ofLine: number)), from: editor).y)
				}
			}
		}
		while lineChecks.count < shownLines.count {
			let check = NSButton(checkboxWithTitle: "", target: self, action: #selector(lineToggled(_:)))
			check.controlSize = .mini
			check.tag = lineChecks.count
			check.toolTip = Strings.git.lineInCommit
			check.sizeToFit()
			gutter.addSubview(check)
			lineChecks.append(check)
		}
		for (index, check) in lineChecks.enumerated() {
			check.isHidden = index >= shownLines.count
			guard !check.isHidden, let choice = choices[shownLines[index].region] else { continue }
			let line = shownLines[index]
			check.state = (line.isOld ? choice.chosen.removed : choice.chosen.added).contains(line.number) ? .on : .off
			check.isEnabled = !isChoosing
			check.setAccessibilityLabel(Strings.git.inCommit(name: change.path + ":" + String(line.number + 1)))
			check.setFrameOrigin(NSPoint(x: line.isOld ? 2 : gutterWidth.constant - check.frame.width - 2,
			                             y: origins[index] + (right.lineHeight - check.frame.height) / 2))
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
		let targetClip = (fromLeft ? rightScroll : leftScroll).contentView
		let y = self.y(top, from: source, to: target)
		let height = max(0, target.frame.height - targetClip.bounds.height)
		// The line numbers of one side may be wider.
		let x = clip.bounds.minX + clip.contentInsets.left - targetClip.contentInsets.left
		targetClip.scroll(to: NSPoint(x: x, y: top == 0 ? clip.bounds.minY : min(max(0, y), height)))
		targetClip.superview.flatMap { $0 as? NSScrollView }?.reflectScrolledClipView(targetClip)
		placeChecks()
		updateNavigation()
	}

	/// The place of the other side that belongs to `top`.
	private func y(_ top: CGFloat, from source: EditorView, to target: EditorView) -> CGFloat {
		let fromLeft = source === left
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
		return target.y(ofLine: max(0, min(other, target.rope.lineCount - 1))) + top - source.y(ofLine: line)
	}

	/// The side with less text gets space below it, so both reach the same lines at their ends.
	private func alignEnds() {
		let height = rightScroll.contentView.bounds.height
		for (source, target) in [(left, right), (right, left)] {
			let end = max(0, source.textHeight - height)
			target.trailingSpace = end == 0 ? 0 : max(0, y(end, from: source, to: target) + height - target.textHeight)
		}
	}
}

private final class CheckColumn: NSView {
	override var isFlipped: Bool { true }
}
