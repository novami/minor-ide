import AppKit
import MinorUI

/// The templates of the user's settings.json. Read again only when the file changed, as completion asks
/// for them with every new word.
@MainActor
enum CodeTemplates {
	private static var loaded: (changed: Date?, size: Int?, list: [CodeTemplate])?

	static var all: [CodeTemplate] {
		let url = SettingsFile.userURL
		let values = try? FileManager.default.attributesOfItem(atPath: url.path)
		let changed = values?[.modificationDate] as? Date, size = values?[.size] as? Int
		if let loaded, loaded.changed == changed, loaded.size == size { return loaded.list }
		let list = SettingsFile.load(url)?.templates ?? []
		loaded = (changed, size, list)
		return list
	}

	static func items(for document: TextDocument, path: String?) -> [CompletionItem] {
		let all = all
		guard !all.isEmpty else { return [] }
		let language = path.map { Language.id(forFile: $0) } ?? (document.language?.name == SyntaxLanguage.sql.name ? "sql" : "text")
		return all.filter { $0.applies(to: language) }.compactMap { $0.item(indent: document.format.indentUnit) }
	}
}

/// Code › Code Templates: the list of the user's templates and the selected one. Everything is saved
/// at once, or nothing with Cancel.
@MainActor
final class TemplatesSheet: NSObject, NSTextFieldDelegate, NSTextViewDelegate {
	let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 820, height: 460), styleMask: [.titled, .resizable],
	                    backing: .buffered, defer: true)
	private(set) var drafts: [CodeTemplate]
	private let saved: [CodeTemplate]
	/// A new template starts with them.
	private let language: String, code: String
	private let store: SettingsStore
	private var selected: Int?

	private let list = SheetList(label: Strings.templates.title)
	private let grid = NSGridView()
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.templates.empty)
	private let name = NSTextField()
	private let languages = NSPopUpButton()
	private let detail = NSTextField()
	private let scroll = NSTextView.scrollableTextView()
	private let text: NSTextView
	private let note = SavedSheet.note("")
	private let saveButton = NSButton(title: Strings.common.save, target: nil, action: nil)

	/// `language` and `code` come from the editor, `code` is what is selected there.
	init(store: SettingsStore = SettingsStore(), language: String, code: String) {
		self.store = store
		store.load()
		saved = store.file.templates
		drafts = saved
		(self.language, self.code) = (language, code)
		text = scroll.documentView as? NSTextView ?? NSTextView()
		super.init()
		build()
		// Selected code is there to become a template.
		if !code.isEmpty { add() } else { select(drafts.isEmpty ? nil : 0) }
	}

	func present(on window: NSWindow) {
		// The completion handler keeps the sheet alive while it is shown.
		window.beginSheet(panel) { _ in _ = self }
	}

	// MARK: Building

	private func build() {
		panel.title = Strings.templates.title
		panel.contentMinSize = NSSize(width: 700, height: 400)
		let buttons = buildButtons(), list = list.view
		self.list.names = { [weak self] in self?.drafts.map(\.name) ?? [] }
		self.list.onSelect = { [weak self] in self?.select($0) }
		self.list.onAdd = { [weak self] in self?.addPressed() }
		self.list.onRemove = { [weak self] in self?.removePressed() }
		buildGrid()
		emptyLabel.textColor = .secondaryLabelColor
		emptyLabel.alignment = .center
		let content = NSView()
		for v in [list, grid, emptyLabel, buttons] as [NSView] {
			v.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(v)
		}
		NSLayoutConstraint.activate([
			list.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
			list.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
			list.widthAnchor.constraint(equalToConstant: 190),
			list.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -20),
			grid.topAnchor.constraint(equalTo: list.topAnchor),
			grid.leadingAnchor.constraint(equalTo: list.trailingAnchor, constant: 20),
			grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			grid.bottomAnchor.constraint(equalTo: list.bottomAnchor),
			emptyLabel.centerXAnchor.constraint(equalTo: grid.centerXAnchor),
			emptyLabel.centerYAnchor.constraint(equalTo: list.centerYAnchor),
			emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
			buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
			buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
		])
		panel.contentView = content
		panel.initialFirstResponder = name
	}

	private func buildGrid() {
		for field in [name, detail] {
			field.delegate = self
			field.keepOnOneLine()
		}
		name.placeholderString = Strings.common.required
		languages.target = self
		languages.action = #selector(languagePicked(_:))
		for (id, title) in [("*", Strings.settings.allLanguages)] + FormatSettingsView.languages + [("text", Strings.format.plainText)] {
			let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
			item.representedObject = id
			languages.menu?.addItem(item)
		}
		text.delegate = self
		text.isRichText = false
		text.allowsUndo = true
		text.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
		text.isAutomaticQuoteSubstitutionEnabled = false
		text.isAutomaticDashSubstitutionEnabled = false
		text.isAutomaticTextReplacementEnabled = false
		text.isAutomaticSpellingCorrectionEnabled = false
		text.textContainerInset = NSSize(width: 0, height: 4)
		text.setAccessibilityLabel(Strings.templates.code)
		scroll.borderType = .lineBorder
		scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true
		scroll.setContentHuggingPriority(.init(1), for: .vertical)
		for (label, view) in [
			(Strings.templates.name, name), (Strings.settings.language, languages), (Strings.templates.description, detail),
			(Strings.templates.code, scroll),
		] as [(String, NSView)] {
			let field = NSTextField(labelWithString: label.label)
			field.alignment = .right
			// The fields take the free width.
			field.setContentHuggingPriority(.required, for: .horizontal)
			view.setContentHuggingPriority(.init(1), for: .horizontal)
			grid.addRow(with: [field, view])
		}
		grid.addRow(with: [NSGridCell.emptyContentView, note])
		grid.rowSpacing = 8
		grid.columnSpacing = 8
		grid.column(at: 0).xPlacement = .trailing
		grid.column(at: 1).xPlacement = .fill
		grid.rowAlignment = .firstBaseline
		grid.row(at: 3).rowAlignment = .none
		grid.row(at: 3).yPlacement = .fill
		grid.cell(atColumnIndex: 0, rowIndex: 3).yPlacement = .top
		note.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
	}

	private func buildButtons() -> NSView {
		let cancel = NSButton(title: Strings.common.cancel, target: self, action: #selector(cancelPressed(_:)))
		cancel.keyEquivalent = "\u{1b}"
		saveButton.keyEquivalent = "\r"
		saveButton.target = self
		saveButton.action = #selector(savePressed(_:))
		let stack = NSStackView(views: [cancel, saveButton])
		stack.spacing = 12
		return stack
	}

	// MARK: Showing

	func select(_ index: Int?) {
		selected = index
		list.reload(selecting: index)
		grid.isHidden = index == nil
		emptyLabel.isHidden = index != nil
		if let index {
			let shown = drafts[index]
			name.stringValue = shown.name
			detail.stringValue = shown.detail
			text.string = shown.text
			// Undo must not bring the text of another template.
			text.undoManager?.removeAllActions(withTarget: text)
			let known = languages.menu?.items.firstIndex { $0.representedObject as? String == shown.language }
			// One written by hand in settings.json that the list does not know stays as it is.
			languages.selectItem(at: known ?? -1)
		}
		update()
	}

	/// What keeps the template from being saved.
	private func problem(of index: Int) -> String? {
		let template = drafts[index]
		if !CodeTemplate.isName(template.name) { return Strings.templates.badName }
		if template.text.isEmpty { return Strings.templates.noCode }
		let isTwice = drafts.enumerated().contains { $0.offset != index && $0.element.name == template.name && $0.element.language == template.language }
		return isTwice ? Strings.templates.repeated(name: template.name) : nil
	}

	private func update() {
		let problem = store.unreadable ? Strings.templates.unreadable : selected.flatMap(problem(of:))
		note.stringValue = problem ?? Strings.templates.hint(example: "${1:text}")
		note.textColor = problem == nil ? .secondaryLabelColor : .systemRed
		list.removeButton.isEnabled = selected != nil
		saveButton.isEnabled = problem == nil && drafts != saved
		if store.unreadable { emptyLabel.stringValue = Strings.templates.unreadable }
	}

	// MARK: Editing

	func controlTextDidChange(_ notification: Notification) {
		guard let selected else { return }
		drafts[selected].name = SavedSheet.trimmed(name)
		drafts[selected].detail = SavedSheet.trimmed(detail)
		if notification.object as? NSTextField === name {
			list.reloadName(at: selected)
		}
		update()
	}

	func textDidChange(_ notification: Notification) {
		guard let selected else { return }
		drafts[selected].text = text.string
		update()
	}

	@objc private func languagePicked(_ sender: Any?) {
		guard let selected, let id = languages.selectedItem?.representedObject as? String else { return }
		drafts[selected].language = id
		update()
	}

	private func add() {
		drafts.append(CodeTemplate(name: "", language: language, text: CodeTemplate.escaping(code)))
		select(drafts.count - 1)
		panel.makeFirstResponder(name)
	}

	private func addPressed() {
		panel.makeFirstResponder(nil)
		add()
	}

	private func removePressed() {
		guard let index = selected else { return }
		panel.makeFirstResponder(nil)
		drafts.remove(at: index)
		select(drafts.isEmpty ? nil : min(index, drafts.count - 1))
	}

	@objc private func cancelPressed(_ sender: Any?) { close() }

	/// An incomplete template is shown instead.
	@objc func savePressed(_ sender: Any?) {
		panel.makeFirstResponder(nil)
		if let incomplete = drafts.indices.first(where: { problem(of: $0) != nil }) { return select(incomplete) }
		store.set(nil, "templates", drafts.isEmpty ? nil : .array(drafts.map(\.json)))
		guard !store.unreadable else { return update() }
		close()
	}

	private func close() { panel.sheetParent?.endSheet(panel) }
}

extension DocumentWindow {
	/// Code › Code Templates. Code selected in the editor starts a new one.
	@objc func editCodeTemplates(_ sender: Any?) {
		guard window.attachedSheet == nil else { return }
		templatesSheet().present(on: window)
	}

	func templatesSheet() -> TemplatesSheet {
		let editor = focusedPane.editor, selection = editor.selections.primary.range
		let language = document.url.map { Language.id(forFile: $0.path) } ?? "*"
		return TemplatesSheet(language: language, code: selection.count > 20_000 ? "" : CodeTemplates.unindented(editor.rope.string(in: selection)))
	}
}

extension CodeTemplates {
	/// Without the indentation all lines after the first share. The first is often selected from its text on.
	static func unindented(_ code: String) -> String {
		let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
		let indents = lines.dropFirst().filter { !$0.allSatisfy(\.isWhitespace) }.map { $0.prefix { $0 == " " || $0 == "\t" } }
		guard var shared = indents.first else { return code }
		for indent in indents { while !indent.hasPrefix(shared) { shared = shared.dropLast() } }
		return lines.map { $0.hasPrefix(shared) ? $0.dropFirst(shared.count) : $0 }.joined(separator: "\n")
	}
}
