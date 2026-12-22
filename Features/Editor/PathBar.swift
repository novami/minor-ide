import AppKit

/// The clickable way to the caret in the status bar: folders and file of the project, then the
/// declarations around the caret. A folder or file lists its folder, a declaration lists all of
/// the file's. Narrow windows shorten it from the left.
@MainActor
final class PathBar: NSStackView {
	private struct Segment: Equatable {
		var title: String
		/// The folder its menu lists, nil for a declaration.
		var folder: URL?
	}

	weak var owner: DocumentWindow?
	private var segments: [Segment] = []
	/// What the segments were made for: a caret moving within its line changes nothing.
	private var shown: Shown?

	private struct Shown: Equatable {
		var url: URL?
		var line, version: Int
		var language: String?
	}

	private static let languages: Set<String> = ["php", "go", "js", "jsx", "mjs", "ts", "tsx"]
	/// The declarations menu reads every line, longer files get none.
	private static let maxMenuLines = 20000
	private static let maxMenuFiles = 300

	init() {
		super.init(frame: .zero)
		spacing = 4
		// Narrower than its content it drops whole segments (`setVisibilityPriority`).
		setClippingResistancePriority(.defaultLow, for: .horizontal)
		setHuggingPriority(.defaultLow - 1, for: .horizontal)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	/// What the bar shows, for snapshot runs.
	var summary: String { segments.map(\.title).joined(separator: " › ") }

	func update() {
		guard let owner else { return }
		let editor = owner.focusedPane.editor
		let now = Shown(url: owner.document.url, line: editor.rope.line(containing: editor.selections.primary.head),
		                version: editor.document.version, language: editor.document.language?.name)
		guard now != shown else { return }
		shown = now
		let new = fileSegments(owner) + declarationSegments(editor, url: owner.document.url)
		guard new != segments else { return }
		segments = new
		views.forEach { removeView($0) }
		for (index, segment) in new.enumerated() {
			// The leftmost give way first, each with the arrow after it. The last one stays.
			let priority = index == new.count - 1 ? NSStackView.VisibilityPriority.mustHold : .init(Float(500 + index))
			if index > 0 {
				let arrow = label("›")
				addArrangedSubview(arrow)
				setVisibilityPriority(.init(Float(499 + index)), for: arrow)
			}
			let button = NSButton(title: segment.title, target: self, action: #selector(showMenu(_:)))
			button.isBordered = false
			button.controlSize = .small
			button.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
			button.contentTintColor = .secondaryLabelColor
			button.lineBreakMode = .byTruncatingTail
			button.tag = index
			button.setContentCompressionResistancePriority(index == new.count - 1 ? .defaultLow - 1 : .defaultHigh, for: .horizontal)
			addArrangedSubview(button)
			setVisibilityPriority(priority, for: button)
		}
	}

	private func label(_ text: String) -> NSTextField {
		let label = NSTextField(labelWithString: text)
		label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		label.textColor = .tertiaryLabelColor
		return label
	}

	private func fileSegments(_ owner: DocumentWindow) -> [Segment] {
		guard let url = owner.document.url?.standardizedFileURL else { return [] }
		let parts = url.pathComponents
		var first = parts.count - 1
		if let root = owner.project?.url.standardizedFileURL.pathComponents, parts.starts(with: root), root.count < parts.count {
			first = root.count
		}
		return (first..<parts.count).map { index in
			Segment(title: parts[index], folder: URL(fileURLWithPath: NSString.path(withComponents: Array(parts[..<index])), isDirectory: true))
		}
	}

	private func declarationSegments(_ editor: EditorView, url: URL?) -> [Segment] {
		guard let url, Self.languages.contains(url.pathExtension.lowercased()), !editor.document.isSimplified else { return [] }
		let rope = editor.rope
		let line = rope.line(containing: editor.selections.primary.head)
		let headers = rope.scopeHeaders(around: line, tabWidth: editor.format.tabWidth) + [line]
		return headers.compactMap { Declaration.name(in: Self.text(rope, $0)) }.map { Segment(title: $0, folder: nil) }
	}

	private static func text(_ rope: Rope, _ line: Int) -> String {
		let range = rope.lineRange(line)
		return String(decoding: rope.bytes(in: range.lowerBound..<min(range.upperBound, range.lowerBound + 256)), as: UTF8.self)
	}

	@objc private func showMenu(_ sender: NSButton) {
		guard segments.indices.contains(sender.tag) else { return }
		let segment = segments[sender.tag]
		let menu = segment.folder.map { fileMenu($0, current: segment.title) } ?? declarationMenu(current: segment.title)
		guard !menu.items.isEmpty else { return }
		menu.popUp(positioning: menu.items.first { $0.state == .on }, at: .zero, in: sender)
	}

	private func fileMenu(_ folder: URL, current: String) -> NSMenu {
		let menu = NSMenu()
		let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey],
		                                                          options: .skipsHiddenFiles)) ?? []
		let names = files.filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
			.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
		for file in names.prefix(Self.maxMenuFiles) {
			let item = menu.addItem(withTitle: file.lastPathComponent, action: #selector(openFile(_:)), keyEquivalent: "")
			item.target = self
			item.representedObject = file
			item.state = file.lastPathComponent == current ? .on : .off
		}
		return menu
	}

	private func declarationMenu(current: String) -> NSMenu {
		let menu = NSMenu()
		guard let editor = owner?.focusedPane.editor else { return menu }
		let rope = editor.rope
		guard rope.lineCount <= Self.maxMenuLines else { return menu }
		for line in 0..<rope.lineCount {
			let text = Self.text(rope, line)
			guard let name = Declaration.name(in: text) else { continue }
			let item = menu.addItem(withTitle: name, action: #selector(jump(_:)), keyEquivalent: "")
			item.target = self
			item.tag = line
			item.indentationLevel = min(3, text.prefix { $0 == " " || $0 == "\t" }.count / (text.hasPrefix("\t") ? 1 : 4))
			item.state = name == current ? .on : .off
		}
		return menu
	}

	@objc private func openFile(_ sender: NSMenuItem) {
		guard let url = sender.representedObject as? URL else { return }
		owner?.recordJump()
		(NSApp.delegate as? AppDelegate)?.open(url)
	}

	@objc private func jump(_ sender: NSMenuItem) {
		guard let owner else { return }
		owner.recordJump()
		owner.focusedPane.editor.reveal(line: sender.tag)
		owner.window.makeFirstResponder(owner.focusedPane.editor)
	}
}
