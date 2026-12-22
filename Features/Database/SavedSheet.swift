import AppKit
import MinorUI

/// The sheet for adding or editing a saved item with a login: the fields every kind has, testing,
/// saving and deleting. The password is loaded from the Keychain and written only when changed.
///
/// Subclasses add their rows between `addFirstRows` and `finish`, and override the methods under
/// "For subclasses".
@MainActor
class SavedSheet: NSObject, NSTextFieldDelegate {
	let isNew: Bool
	let scope: ScopePicker
	/// Where the edited item is saved, nil for a new one.
	let oldScope: SavedScope?
	let panel: NSPanel
	let grid = NSGridView()
	let kind = NSPopUpButton()
	let name = NSTextField()
	let host = NSTextField()
	let port = NSTextField()
	let user = NSTextField()
	let password = NSSecureTextField()
	let production: NSButton
	private let saveButton: NSButton
	private let testButton = NSButton(title: Strings.database.testConnection, target: nil, action: nil)
	private let spinner = NSProgressIndicator()
	private let status = NSTextField(wrappingLabelWithString: "")
	private let statusIcon = NSImageView()
	private var statusRow: NSGridRow?
	private var testing: Task<Void, Never>?
	/// The password as loaded from the Keychain (nil while loading), an unchanged one is not written again.
	private var loadedPassword: String?

	/// `production` is the title of the check box.
	init(project: Project, in scope: SavedScope?, isNew: Bool, title: String, production: String) {
		self.isNew = isNew
		self.scope = ScopePicker(project: project, current: scope)
		oldScope = scope
		panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 460, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
		self.production = NSButton(checkboxWithTitle: production, target: nil, action: nil)
		saveButton = NSButton(title: isNew ? Strings.common.add : Strings.common.save, target: nil, action: nil)
		super.init()
		panel.title = title
		follow([kind, self.production])
		follow(fields: [name, host, port, user, password])
		name.placeholderString = Strings.common.required
		password.placeholderString = Strings.connection.storedInKeychain
		port.alignment = .right
		port.widthAnchor.constraint(equalToConstant: 64).isActive = true
	}

	/// Shows the sheet on `window`.
	func present(on window: NSWindow) {
		// The completion handler keeps the sheet alive while it is shown.
		window.beginSheet(panel) { _ in _ = self }
	}

	// MARK: For subclasses

	/// A field changed: shows the rows that apply and calls `allow`.
	func update() {}

	/// Test Connection: calls `runTest` when the details are complete.
	func test() {}

	/// Add or Save: calls `runSave` when the details are complete.
	func save() {}

	/// Delete…: calls `confirmRemoval`.
	func remove() {}

	// MARK: Building

	/// Has `update` called when a control changes.
	func follow(_ controls: [NSControl]) {
		for control in controls {
			control.target = self
			control.action = #selector(changed(_:))
		}
	}

	func follow(fields: [NSTextField]) {
		for field in fields {
			field.delegate = self
			field.keepOnOneLine()
		}
	}

	@discardableResult
	func addRow(_ view: NSView) -> NSGridRow { grid.addRow(with: [NSGridCell.emptyContentView, view]) }

	@discardableResult
	func addRow(_ label: String, _ view: NSView) -> NSGridRow {
		let field = NSTextField(labelWithString: label.label)
		field.alignment = .right
		return grid.addRow(with: [field, view])
	}

	func addFirstRows(kinds: [String]) {
		kind.addItems(withTitles: kinds)
		addRow(Strings.connection.availableIn, scope.popup)
		addRow(Strings.connection.type, kind)
		addRow(Strings.common.name, name)
	}

	/// The host with the port.
	func addHostRow() -> NSGridRow {
		addRow(Strings.connection.host, Self.row([host, NSTextField(labelWithString: Strings.connection.port.label), port]))
	}

	/// Views next to each other. The first one takes the free width.
	static func row(_ views: [NSView]) -> NSStackView {
		let stack = NSStackView(views: views)
		stack.spacing = 6
		views.first?.setContentHuggingPriority(.defaultLow, for: .horizontal)
		return stack
	}

	static func note(_ text: String) -> NSTextField {
		let note = NSTextField(wrappingLabelWithString: text)
		note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		note.textColor = .secondaryLabelColor
		return note
	}

	/// Adds the last rows and the buttons, and puts the sheet together.
	func finish(productionHint: String) {
		addRow(production)
		addRow(Self.note(productionHint))
		grid.rowSpacing = 8
		grid.columnSpacing = 8
		grid.column(at: 0).xPlacement = .trailing
		grid.rowAlignment = .firstBaseline
		grid.column(at: 1).width = 300
		// The fields fill the column, a typed text must not shrink them.
		grid.column(at: 1).xPlacement = .fill

		let cancel = NSButton(title: Strings.menu.close, target: self, action: #selector(cancelPressed(_:)))
		cancel.keyEquivalent = "\u{1b}"
		saveButton.target = self
		saveButton.action = #selector(savePressed(_:))
		saveButton.keyEquivalent = "\r"
		testButton.target = self
		testButton.action = #selector(testPressed(_:))
		let buttons = NSStackView(views: [cancel, saveButton])
		buttons.spacing = 12
		spinner.style = .spinning
		spinner.controlSize = .small
		spinner.isDisplayedWhenStopped = false
		status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		status.preferredMaxLayoutWidth = 270
		status.isSelectable = true
		statusIcon.isHidden = true
		let result = NSStackView(views: [spinner, statusIcon, status])
		result.spacing = 6
		result.alignment = .centerY
		statusRow = addRow(result)
		statusRow?.isHidden = true
		addRow(testButton)
		grid.cell(for: result)?.xPlacement = .leading
		grid.cell(for: testButton)?.xPlacement = .leading

		let content = NSView()
		for v in [grid, buttons] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(v)
		}
		NSLayoutConstraint.activate([
			grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
			grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
			grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			buttons.topAnchor.constraint(equalTo: grid.bottomAnchor, constant: 20),
			buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
		])
		if !isNew { addRemoveButton(to: content, beside: buttons) }
		panel.contentView = content
		panel.initialFirstResponder = name
	}

	/// A red button under the fields, level with Close and Save.
	private func addRemoveButton(to content: NSView, beside buttons: NSView) {
		let button = NSButton(title: Strings.savedList.delete.withEllipsis, target: self, action: #selector(removePressed(_:)))
		button.image = NSImage.symbol("trash", nil)
		button.imagePosition = .imageLeading
		button.bezelColor = .systemRed
		button.hasDestructiveAction = true
		button.translatesAutoresizingMaskIntoConstraints = false
		content.addSubview(button)
		NSLayoutConstraint.activate([
			button.leadingAnchor.constraint(equalTo: testButton.leadingAnchor),
			button.centerYAnchor.constraint(equalTo: buttons.centerYAnchor),
			button.trailingAnchor.constraint(lessThanOrEqualTo: buttons.leadingAnchor, constant: -12),
		])
	}

	// MARK: Fields

	static func trimmed(_ field: NSTextField) -> String { field.stringValue.trimmingCharacters(in: .whitespaces) }

	/// The text of an optional field, nil when it is blank.
	static func optional(_ field: NSTextField) -> String? {
		let text = trimmed(field)
		return text.isEmpty ? nil : text
	}

	/// An optional number, anything but a number is invalid (-1).
	static func number(_ field: NSTextField) -> Int? { optional(field).map { Int($0) ?? -1 } }

	/// Asks for a file with a sheet of its own.
	func choose(_ message: String, inSSHFolder: Bool = false, _ use: @escaping @MainActor (URL) -> Void) {
		let open = NSOpenPanel()
		open.message = message
		if inSSHFolder {
			open.showsHiddenFiles = true
			open.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
		}
		open.beginSheetModal(for: panel) { [weak self] response in
			guard response == .OK, let url = open.url, let self else { return }
			MainActor.assumeIsolated {
				use(url)
				self.update()
			}
		}
	}

	/// Enables the buttons when the details are complete.
	func allow(_ isComplete: Bool) {
		saveButton.isEnabled = isComplete
		testButton.isEnabled = isComplete && testing == nil
	}

	// MARK: Password

	/// Fills in the saved password of an edited item.
	func loadPassword(_ load: @escaping @MainActor () async -> String?) {
		guard !isNew else { return loadedPassword = "" }
		Task {
			let saved = await load() ?? ""
			loadedPassword = saved
			if password.stringValue.isEmpty { password.stringValue = saved }
		}
	}

	/// The password to test with. nil means the saved one: the field is untouched and the Keychain
	/// has not answered yet.
	var testedPassword: String? {
		let typed = password.stringValue
		return isNew || !typed.isEmpty || loadedPassword != nil ? typed : nil
	}

	/// The password to save, nil keeps the saved one, also when the field is empty because that one
	/// has not loaded yet.
	var changedPassword: String? {
		let typed = password.stringValue
		return typed == loadedPassword || (loadedPassword == nil && typed.isEmpty) ? nil : typed
	}

	// MARK: Actions

	/// Runs a test of the entered details and shows what it says, or its error.
	func runTest(_ work: @escaping @MainActor () async throws -> String) {
		guard testing == nil else { return }
		show(nil, busy: true)
		testing = Task {
			let message: (String, Bool)
			do {
				message = (try await work(), true)
			} catch {
				message = (error.localizedDescription, false)
			}
			testing = nil
			show(message, busy: false)
			update()
		}
		update()
	}

	private func show(_ message: (text: String, ok: Bool)?, busy: Bool) {
		status.stringValue = message?.text ?? ""
		status.textColor = message?.ok == false ? .systemRed : .secondaryLabelColor
		status.isHidden = message == nil
		statusIcon.isHidden = message == nil
		if let message {
			let icon = MinorStyle.resultIcon(ok: message.ok)
			statusIcon.image = icon.image
			statusIcon.contentTintColor = icon.tint
		}
		spinner.isHidden = !busy // a stopped one would still take its place
		if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
		statusRow?.isHidden = message == nil && !busy
	}

	/// Saves and closes, an error keeps the sheet open.
	func runSave(_ work: @escaping @MainActor () async throws -> Void) {
		saveButton.isEnabled = false
		Task {
			do {
				try await work()
				close()
			} catch {
				saveButton.isEnabled = true
				NSAlert(error: error).beginSheetModal(for: panel, completionHandler: nil)
			}
		}
	}

	func confirmRemoval(of name: String, explanation: String, _ remove: @escaping @MainActor () async throws -> Void) {
		SavedList.confirmRemoval(of: name, explanation: explanation, on: panel, remove: remove, done: { [weak self] in self?.close() })
	}

	private func close() {
		testing?.cancel()
		panel.sheetParent?.endSheet(panel)
	}

	@objc private func changed(_ sender: Any?) { update() }
	func controlTextDidChange(_ obj: Notification) { update() }

	@objc private func testPressed(_ sender: Any?) { test() }
	@objc private func savePressed(_ sender: Any?) { save() }
	@objc private func removePressed(_ sender: Any?) { remove() }
	@objc private func cancelPressed(_ sender: Any?) { close() }
}
