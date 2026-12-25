import AppKit

/// The environment variables of a run configuration being edited: a name, a value and whether
/// that one belongs in the Keychain, on a row each.
@MainActor
final class EnvironmentRows: NSObject, NSTextFieldDelegate {
	struct Item: Equatable {
		var name = ""
		/// Of a secret one only what was typed now.
		var value = ""
		var isSecret = false
		/// The name its value is saved under in the Keychain.
		var storedName: String?
		/// Nothing is saved there on this Mac yet, a colleague made the variable.
		var isMissing = false
		/// The user decided about the Keychain, so the name no longer does.
		var isDecided = false

		var isBlank: Bool { name.isEmpty && value.isEmpty && storedName == nil }

		/// Sends a value that seems secret to the Keychain, unless the user decided.
		mutating func protect() {
			if !isDecided, !isSecret { isSecret = DebugArguments.isSecret(variable: name, value: value) }
		}
	}

	let view = NSScrollView()
	private(set) var items: [Item] = []
	/// Called after an edit by the user.
	var onChange: (() -> Void)?
	private let stack = FlippedStack()

	private final class FlippedStack: NSStackView {
		override var isFlipped: Bool { true }
	}

	override init() {
		super.init()
		stack.orientation = .vertical
		stack.alignment = .leading
		stack.spacing = 6
		stack.edgeInsets = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)
		stack.translatesAutoresizingMaskIntoConstraints = false
		view.documentView = stack
		view.hasVerticalScroller = true
		view.borderType = .lineBorder
		view.drawsBackground = false
		view.setAccessibilityLabel(Strings.runConfiguration.environment)
		NSLayoutConstraint.activate([
			stack.topAnchor.constraint(equalTo: view.contentView.topAnchor),
			stack.leadingAnchor.constraint(equalTo: view.contentView.leadingAnchor),
			stack.widthAnchor.constraint(equalTo: view.contentView.widthAnchor),
		])
	}

	func show(_ items: [Item]) {
		self.items = items
		rebuild()
	}

	/// Tells which of the secret variables have no value yet.
	func mark(missing names: Set<String>) {
		for index in items.indices { items[index].isMissing = items[index].storedName.map(names.contains) == true }
		rebuildKeepingFocus()
	}

	private func rebuild() {
		for row in stack.arrangedSubviews { row.removeFromSuperview() }
		for index in items.indices {
			let row = row(index)
			stack.addArrangedSubview(row)
			row.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -12).isActive = true
		}
		let add = NSButton(title: Strings.runConfiguration.addVariable, target: self, action: #selector(addPressed(_:)))
		add.controlSize = .small
		stack.addArrangedSubview(add)
	}

	private func row(_ index: Int) -> NSView {
		let item = items[index]
		let name = NSTextField(string: item.name)
		name.placeholderString = Strings.common.name
		name.setAccessibilityLabel(Strings.common.name)
		name.widthAnchor.constraint(equalToConstant: 130).isActive = true
		let value = item.isSecret ? NSSecureTextField(string: item.value) : NSTextField(string: item.value)
		value.placeholderString = !item.isSecret || item.storedName == nil ? Strings.runConfiguration.value
			: item.isMissing ? Strings.runConfiguration.notEntered : Strings.connection.storedInKeychain
		value.setAccessibilityLabel(Strings.runConfiguration.value)
		value.setContentHuggingPriority(.init(1), for: .horizontal)
		value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		for (field, column) in [(name, 0), (value, 1)] {
			field.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
			field.tag = index * 2 + column
			field.delegate = self
			field.keepOnOneLine()
		}
		let box = NSButton(checkboxWithTitle: Strings.runConfiguration.inKeychain, target: self, action: #selector(secrecyChanged(_:)))
		box.controlSize = .small
		box.state = item.isSecret ? .on : .off
		box.tag = index
		let remove = NSButton(image: NSImage.symbol("minus.circle", Strings.savedList.delete), target: self,
		                      action: #selector(removePressed(_:)))
		remove.isBordered = false
		remove.tag = index
		remove.toolTip = Strings.savedList.delete
		let row = NSStackView(views: [name, value, box, remove])
		row.spacing = 6
		return row
	}

	// MARK: Editing

	func controlTextDidChange(_ notification: Notification) {
		guard let field = notification.object as? NSTextField, items.indices.contains(field.tag / 2) else { return }
		if field.tag % 2 == 0 {
			items[field.tag / 2].name = field.stringValue.trimmingCharacters(in: .whitespaces)
		} else {
			items[field.tag / 2].value = field.stringValue
		}
		onChange?()
	}

	/// Not while typing: the field of the value is exchanged for one that hides it.
	func controlTextDidEndEditing(_ notification: Notification) {
		guard let field = notification.object as? NSTextField, items.indices.contains(field.tag / 2) else { return }
		let index = field.tag / 2, wasSecret = items[index].isSecret
		items[index].protect()
		guard items[index].isSecret != wasSecret else { return }
		onChange?()
		// After the focus has moved, so that it is found again.
		DispatchQueue.main.async { [weak self] in self?.rebuildKeepingFocus() }
	}

	private func rebuildKeepingFocus() {
		let window = view.window
		let focused = (window?.firstResponder as? NSTextView)?.delegate as? NSTextField
		let tag = focused.flatMap { $0.isDescendant(of: stack) ? $0.tag : nil }
		rebuild()
		if let tag, let field = field(tag) { window?.makeFirstResponder(field) }
	}

	private func field(_ tag: Int) -> NSTextField? {
		stack.arrangedSubviews.lazy.flatMap(\.subviews).compactMap { $0 as? NSTextField }.first { $0.tag == tag }
	}

	@objc private func secrecyChanged(_ sender: NSButton) {
		guard items.indices.contains(sender.tag) else { return }
		items[sender.tag].isSecret = sender.state == .on
		items[sender.tag].isDecided = true
		onChange?()
		rebuildKeepingFocus()
	}

	@objc private func addPressed(_ sender: Any?) {
		items.append(Item())
		onChange?()
		rebuild()
		if let field = field((items.count - 1) * 2) {
			view.window?.makeFirstResponder(field)
			stack.layoutSubtreeIfNeeded()
			field.scrollToVisible(field.bounds)
		}
	}

	@objc private func removePressed(_ sender: NSButton) {
		guard items.indices.contains(sender.tag) else { return }
		// Ends the editing of a field that is about to go away.
		view.window?.makeFirstResponder(nil)
		items.remove(at: sender.tag)
		onChange?()
		rebuild()
	}
}
