import AppKit
import MinorUI

/// A window with a list on the left and what its selected row holds on the right, mostly a patch.
///
/// Subclasses override `rowCount`, `cell(row:)` and `showSelected()`. They cannot add optional
/// methods of the table's delegate without `@objc`, AppKit would not find them.
@MainActor
class ListDetailWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	let table = NSTableView()
	let detail: NSTextView
	let split = NSSplitView()
	/// Shown over an empty list.
	let emptyLabel: NSTextField
	private let detailScroll: NSScrollView
	private let list = NSScrollView()
	private var token = 0

	static let dateFormat: DateFormatter = {
		let f = DateFormatter()
		f.dateStyle = .medium
		f.timeStyle = .short
		return f
	}()

	/// `label` names the list for VoiceOver, `listWidth` is the least it takes.
	init(title: String, subtitle: String = "", height: CGFloat = 620, label: String, empty: String = "", listWidth: CGFloat) {
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: height),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		detailScroll = DiffTextView.scrollableTextView()
		detail = detailScroll.documentView as? NSTextView ?? NSTextView()
		emptyLabel = NSTextField(wrappingLabelWithString: empty)
		super.init()
		window.title = title
		window.subtitle = subtitle
		window.isReleasedWhenClosed = false
		detail.isEditable = false
		detail.textContainerInset = NSSize(width: 6, height: 8)
		detail.setAccessibilityLabel(Strings.compare.comparison)
		table.addTableColumn(NSTableColumn(identifier: .init("row")))
		table.headerView = nil
		table.style = .sourceList
		MinorMetrics.twoLineList.apply(to: table)
		table.dataSource = self
		table.delegate = self
		table.setAccessibilityLabel(label)
		list.documentView = table
		list.hasVerticalScroller = true
		list.autohidesScrollers = true
		list.drawsBackground = false
		list.widthAnchor.constraint(greaterThanOrEqualToConstant: listWidth).isActive = true
		emptyLabel.textColor = .secondaryLabelColor
		emptyLabel.alignment = .center
		emptyLabel.isHidden = empty.isEmpty
	}

	/// Puts the window together: a row above the list, the list with its detail (`middle` goes between them, `extra` under
	/// the detail) and a row below them, at the right edge unless it `fills` the width. `right` takes the place of the detail.
	func layOut(top: NSView? = nil, middle: NSView? = nil, right: NSView? = nil, extra: NSView? = nil, bottom: NSView? = nil, bottomFills: Bool = false, divider: CGFloat? = nil) {
		split.isVertical = true
		split.dividerStyle = .thin
		split.addArrangedSubview(list)
		if let middle { split.addArrangedSubview(middle) }
		split.addArrangedSubview(right ?? extra.map(detailStack) ?? detailScroll)
		for at in 0..<split.arrangedSubviews.count - 1 { split.setHoldingPriority(.defaultHigh, forSubviewAt: at) }
		let content = NSView()
		for view in [top, split, bottom, emptyLabel].compactMap({ $0 }) {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		var constraints = [
			split.topAnchor.constraint(equalTo: top?.bottomAnchor ?? content.topAnchor, constant: top == nil ? 0 : 10),
			split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			emptyLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
			emptyLabel.centerYAnchor.constraint(equalTo: split.centerYAnchor),
			emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420),
		]
		if let top {
			constraints += [
				top.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
				top.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
			]
		}
		if let bottom {
			constraints += [
				bottom.topAnchor.constraint(equalTo: split.bottomAnchor, constant: 12),
				bottom.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
				bottom.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
			]
			if bottomFills { constraints.append(bottom.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12)) }
		} else {
			constraints.append(split.bottomAnchor.constraint(equalTo: content.bottomAnchor))
		}
		NSLayoutConstraint.activate(constraints)
		window.contentView = content
		if let divider { split.setPosition(divider, ofDividerAt: 0) }
		window.delegate = self
		window.center()
	}

	private func detailStack(_ extra: NSView) -> NSView {
		let stack = NSStackView(views: [detailScroll, extra])
		stack.orientation = .vertical
		stack.spacing = 8
		stack.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 6, right: 6)
		extra.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -6).isActive = true
		return stack
	}

	/// Brings the window to the front with the focus in the list.
	func show() {
		window.makeKeyAndOrderFront(nil)
		window.makeFirstResponder(table)
	}

	func button(_ title: String, _ action: Selector) -> NSButton {
		let button = NSButton(title: title, target: self, action: action)
		button.bezelStyle = .push
		return button
	}

	// MARK: For subclasses

	var rowCount: Int { 0 }

	func cell(row: Int) -> NSView? { nil }

	/// The selection changed.
	func showSelected() {}

	// MARK: Detail

	/// Shows the patch `load` reads with Git off the main thread, unless another one is asked for meanwhile.
	func showPatch(_ load: @escaping @Sendable (GitTool) -> String?) {
		token += 1
		let current = token
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let text = await Task.detached(priority: .userInitiated) { load(git) }.value
			guard current == token else { return }
			detail.textStorage?.setAttributedString(DiffText.patch(text ?? ""))
			detail.scrollToBeginningOfDocument(nil)
		}
	}

	func clearDetail() {
		token += 1
		detail.string = ""
	}

	// MARK: Rows

	/// A row of two lines, with a bold `heading` of three.
	static func cell(_ title: String, _ info: String, heading: String? = nil) -> NSTableCellView {
		let titleField = NSTextField(labelWithString: title)
		titleField.font = MinorMetrics.twoLineList.font
		let infoField = NSTextField(labelWithString: info)
		infoField.font = MinorMetrics.detailFont
		infoField.textColor = .secondaryLabelColor
		var lines = [titleField, infoField]
		if let heading {
			let field = NSTextField(labelWithString: heading)
			field.font = MinorMetrics.twoLineList.boldFont
			lines.insert(field, at: 0)
		}
		for line in lines { line.lineBreakMode = .byTruncatingTail }
		let stack = NSStackView(views: lines)
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.spacing = 1
		return cell(stack, textField: titleField)
	}

	/// A row holding `stack`, `textField` is what VoiceOver reads.
	static func cell(_ stack: NSStackView, textField: NSTextField) -> NSTableCellView {
		let cell = NSTableCellView()
		stack.translatesAutoresizingMaskIntoConstraints = false
		cell.addSubview(stack)
		NSLayoutConstraint.activate([
			stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
			stack.trailingAnchor.constraint(lessThanOrEqualTo: cell.trailingAnchor, constant: -6),
			stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		cell.textField = textField
		return cell
	}

	// MARK: Delegates

	func windowWillClose(_ notification: Notification) { onClose?() }

	func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

	func tableViewSelectionDidChange(_ notification: Notification) { showSelected() }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? { cell(row: row) }
}
