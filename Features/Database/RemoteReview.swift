import AppKit

/// The server's version of a file next to the one to upload, which can be edited here. When both
/// sides changed, it starts with their changes put together.
@MainActor
final class RemoteReview: NSObject {
	enum Message { case plain, changed, changedAgain }
	enum Decision { case upload(String), discard, cancel }

	let window: NSWindow
	private let mine: String
	private let merged: String
	/// nil above `CompareWindow.sideBySideLimit`, where the result cannot be edited.
	private let view: SideBySideView?
	private var decide: ((Decision) -> Void)?
	private lazy var onlyMine = button(Strings.server.useOnlyMine, #selector(useOnlyMine))

	init(name: String, server: RemoteServer, mine: String, theirs: String, merged: ThreeWayMerge.Result, message: Message, canDiscard: Bool) {
		self.mine = mine
		self.merged = merged.text
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 640), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
		window.isReleasedWhenClosed = false
		window.minSize = NSSize(width: 760, height: 360)
		let isLarge = theirs.utf8.count + merged.text.utf8.count > CompareWindow.sideBySideLimit
		view = isLarge ? nil : SideBySideView(oldLabel: Strings.server.onServerNamed(name: name, server: server.name), newLabel: Strings.server.toUpload)
		super.init()

		var words = switch message {
		case .plain: Strings.server.reviewPlain
		case .changed: Strings.server.reviewChanged
		case .changedAgain: Strings.server.reviewChangedAgain
		}
		if !merged.conflicts.isEmpty {
			let lines = merged.conflicts.prefix(8).map { String($0.lowerBound + 1) }.joined(separator: ", ") + (merged.conflicts.count > 8 ? ", …" : "")
			words += " " + Strings.server.reviewConflicts(lines: lines)
		}
		let text = NSTextField(wrappingLabelWithString: words)
		text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		let warning = NSTextField(wrappingLabelWithString: Strings.server.productionWrites)
		warning.textColor = .systemRed
		warning.isHidden = !server.production

		let comparison: NSView
		if let view {
			view.canRevert = true
			view.isEditable = true
			view.onRevert = { [weak self] in self?.takeTheirs($0) }
			view.onEdit = { [weak self] in self?.update() }
			view.show(old: theirs, new: merged.text)
			comparison = view
		} else {
			let scroll = DiffTextView.scrollableTextView()
			let shown = scroll.documentView as? NSTextView ?? NSTextView()
			shown.isEditable = false
			shown.textStorage?.setAttributedString(CompareWindow.diff(old: theirs, new: merged.text, oldLabel: Strings.server.onServer, newLabel: Strings.server.toUpload))
			comparison = scroll
		}
		let upload = button(Strings.server.upload, #selector(uploadClicked))
		let cancel = button(Strings.common.cancel, #selector(cancelClicked))
		cancel.keyEquivalent = "\u{1b}"
		if !server.production { upload.keyEquivalent = "\r" }
		let discard = button(Strings.server.discardMine, #selector(discardClicked))
		discard.isHidden = !canDiscard
		let previous = symbol("chevron.up", Strings.compare.previousChange, #selector(previousChange))
		let next = symbol("chevron.down", Strings.compare.nextChange, #selector(nextChange))
		previous.isHidden = view == nil
		next.isHidden = view == nil
		let spacer = NSView()
		spacer.setContentHuggingPriority(.init(1), for: .horizontal)
		let buttons = NSStackView(views: [previous, next, discard, onlyMine, spacer, cancel, upload])
		let stack = NSStackView(views: [text, warning, comparison, buttons])
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.spacing = 10
		stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
		for row in stack.arrangedSubviews { row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true }
		comparison.setContentHuggingPriority(.init(1), for: .vertical)
		window.contentView = stack
		update()
	}

	private func button(_ title: String, _ action: Selector) -> NSButton { NSButton(title: title, target: self, action: action) }

	private func symbol(_ symbol: String, _ title: String, _ action: Selector) -> NSButton {
		let button = NSButton(image: .symbol(symbol, title), target: self, action: action)
		button.toolTip = title
		return button
	}

	/// The text that would be uploaded.
	var result: String {
		view?.finishEditing()
		return view.map { $0.newLines.joined(separator: "\n") } ?? merged
	}

	private func update() { onlyMine.isHidden = view == nil || view?.newLines.joined(separator: "\n") == mine }

	func present(over parent: NSWindow) async -> Decision {
		let size = (parent.sheetParent ?? parent).frame.size
		window.setContentSize(NSSize(width: max(760, size.width * 0.92), height: max(360, size.height * 0.85)))
		return await withCheckedContinuation { continuation in
			decide = { continuation.resume(returning: $0) }
			parent.beginSheet(window)
			window.makeFirstResponder(view)
		}
	}

	private func end(_ decision: Decision) {
		guard let decide else { return }
		self.decide = nil
		window.sheetParent?.endSheet(window)
		window.orderOut(nil)
		decide(decision)
	}

	private func takeTheirs(_ block: Int) {
		guard let view else { return }
		view.finishEditing()
		guard view.blocks.indices.contains(block) else { return }
		view.replaceNew(SideBySide.revert(view.blocks[block], old: view.oldLines, new: view.newLines), undoing: view.newLines)
	}

	@objc private func uploadClicked() { end(.upload(result)) }
	@objc private func cancelClicked() { end(.cancel) }
	@objc private func discardClicked() { end(.discard) }
	@objc private func previousChange() { view?.goToChange(forward: false) }
	@objc private func nextChange() { view?.goToChange(forward: true) }
	@objc private func useOnlyMine() {
		guard let view else { return }
		view.finishEditing()
		view.replaceNew(mine.components(separatedBy: "\n"), undoing: view.newLines)
	}
}
