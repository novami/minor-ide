import AppKit
import UniformTypeIdentifiers

/// Database › Table Diagram: the tables of a connection, or of the migrations without one, and how they refer to each other.
@MainActor
final class TableDiagramWindow: NSObject, NSWindowDelegate, NSSearchFieldDelegate {
	/// Tables with more columns altogether start with keys only.
	private static let manyColumns = 400
	private static let zooms: ClosedRange<CGFloat> = 0.05...2

	let window: NSWindow
	/// Nil for the migrations.
	let target: DatabaseTarget?
	let diagram = TableDiagramView()
	private weak var project: Project?
	private let scroll = NSScrollView()
	private let search = NSSearchField()
	private let keysOnly = NSButton(checkboxWithTitle: Strings.diagram.keysOnly, target: nil, action: nil)
	private let message = NSTextField(wrappingLabelWithString: "")
	/// Offered when the database does not answer.
	private let useMigrations = NSButton(title: Strings.migrations.showDiagram.titleCased, target: nil, action: nil)
	private var structures: [TableStructure] = []
	private var hasShown = false
	/// Raised by every load, so a slow earlier one is dropped.
	private var loads = 0
	private var observer: (any NSObjectProtocol)?

	init(_ target: DatabaseTarget?, project: Project) {
		self.target = target
		self.project = project
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720), styleMask: [.titled, .closable, .resizable, .miniaturizable],
		                  backing: .buffered, defer: false)
		super.init()
		window.title = Strings.diagram.title.titleCased
		window.subtitle = target?.connection.name ?? Strings.migrations.title
		window.isReleasedWhenClosed = false
		window.contentMinSize = NSSize(width: 520, height: 300)
		window.delegate = self
		build()
		diagram.onOpen = { [weak self] in self?.showData(of: $0) }
		observer = NotificationCenter.default.addObserver(forName: .databaseSchemaDidChange, object: project.databases, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.load() }
		}
		window.center()
		window.makeKeyAndOrderFront(nil)
		window.makeFirstResponder(diagram)
		load()
	}

	isolated deinit {
		if let observer { NotificationCenter.default.removeObserver(observer) }
	}

	/// The files of the migrations were read again.
	func migrationsChanged() {
		if target == nil { load() }
	}

	private func build() {
		search.placeholderString = Strings.diagram.find
		search.setAccessibilityLabel(Strings.diagram.find)
		search.delegate = self
		search.target = self
		search.action = #selector(findNext(_:))
		(search.cell as? NSSearchFieldCell)?.sendsWholeSearchString = true
		keysOnly.target = self
		keysOnly.action = #selector(keysOnlyChanged(_:))
		func button(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
			SavedPicker.button(symbol, label, target: self, action: action)
		}
		let spacer = NSView()
		spacer.setContentHuggingPriority(.init(1), for: .horizontal)
		let bar = NSStackView(views: [
			search, keysOnly, spacer,
			button("minus.magnifyingglass", Strings.diagram.zoomOut, #selector(zoomOut(_:))),
			button("plus.magnifyingglass", Strings.diagram.zoomIn, #selector(zoomIn(_:))),
			button("arrow.up.left.and.arrow.down.right", Strings.diagram.showAll, #selector(showAll(_:))),
			button("arrow.clockwise", Strings.common.refresh, #selector(refresh(_:))),
			button("square.and.arrow.up", Strings.database.exportAs(format: "PDF"), #selector(exportPDF(_:))),
		])
		bar.spacing = 8
		scroll.documentView = diagram
		scroll.hasVerticalScroller = true
		scroll.hasHorizontalScroller = true
		scroll.autohidesScrollers = true
		scroll.allowsMagnification = true
		(scroll.minMagnification, scroll.maxMagnification) = (Self.zooms.lowerBound, Self.zooms.upperBound)
		scroll.backgroundColor = .underPageBackgroundColor
		message.alignment = .center
		let content = NSView()
		useMigrations.target = self
		useMigrations.action = #selector(showMigrations(_:))
		useMigrations.isHidden = true
		for view in [bar, scroll, message, useMigrations] {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		NSLayoutConstraint.activate([
			bar.topAnchor.constraint(equalTo: content.topAnchor, constant: 8),
			bar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
			bar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),
			search.widthAnchor.constraint(equalToConstant: 220),
			scroll.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 8),
			scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
			message.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
			message.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
			useMigrations.topAnchor.constraint(equalTo: message.bottomAnchor, constant: 12),
			useMigrations.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
			message.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -40),
		])
		window.contentView = content
	}

	func windowWillClose(_ notification: Notification) {
		loads += 1
		if project?.diagramWindow === self { project?.diagramWindow = nil }
	}

	private func load() {
		guard let project else { return }
		loads += 1
		let load = loads
		if structures.isEmpty { say(target == nil ? "" : Strings.common.connecting) }
		Task {
			do {
				let found = if let target { try await project.databases.session(for: target).structures() } else { await project.migrations.read()?.structures ?? [] }
				guard load == loads else { return }
				structures = found
				say(found.isEmpty ? (target == nil ? Strings.migrations.none : Strings.database.noTables) : "")
				if !hasShown, !found.isEmpty {
					keysOnly.state = found.reduce(0) { $0 + $1.columns.count } > Self.manyColumns ? .on : .off
				}
				show()
			} catch is CancellationError {
				if load == loads { say("") }
			} catch {
				guard load == loads else { return }
				say(error.localizedDescription, isError: true)
				guard structures.isEmpty, await project.migrations.read() != nil, load == loads else { return }
				useMigrations.isHidden = false
			}
		}
	}

	private func say(_ text: String, isError: Bool = false) {
		message.stringValue = text
		useMigrations.isHidden = true
		message.textColor = isError ? .systemRed : .secondaryLabelColor
	}

	private func show() {
		guard diagram.show(structures, keysOnly: keysOnly.state == .on) else { return }
		diagram.find(search.stringValue)
		if !hasShown, !structures.isEmpty {
			hasShown = true
			showAll(nil)
		}
	}

	private func showData(of table: SchemaTable) {
		guard let project, let document = (NSApp.delegate as? AppDelegate)?.documents.last(where: { $0.project === project }) else { return }
		guard let target else { return project.migrations.show(table, from: document) }
		Task {
			do {
				try await document.showData(of: table, in: target)
				document.shell.window.makeKeyAndOrderFront(nil)
			} catch is CancellationError {
				// The connection changed meanwhile.
			} catch {
				report(error)
			}
		}
	}

	private func report(_ error: any Error) { NSAlert(error: error).beginSheetModal(for: window) }

	// MARK: Actions

	func controlTextDidChange(_ notification: Notification) { diagram.find(search.stringValue) }

	@objc private func findNext(_ sender: Any?) { diagram.find(search.stringValue, next: true) }

	@objc private func keysOnlyChanged(_ sender: Any?) { show() }

	@objc private func showMigrations(_ sender: Any?) { project?.showDiagram(of: nil) }

	@objc private func refresh(_ sender: Any?) { load() }

	@objc private func zoomIn(_ sender: Any?) { zoom(scroll.magnification * 1.25) }

	@objc private func zoomOut(_ sender: Any?) { zoom(scroll.magnification / 1.25) }

	private func zoom(_ value: CGFloat) {
		let visible = scroll.documentVisibleRect
		scroll.setMagnification(min(max(value, Self.zooms.lowerBound), Self.zooms.upperBound), centeredAt: NSPoint(x: visible.midX, y: visible.midY))
	}

	/// The whole diagram, never larger than its real size.
	@objc private func showAll(_ sender: Any?) {
		let size = diagram.contentSize, room = scroll.frame.size
		guard size.width > 0, size.height > 0, room.width > 0, room.height > 0 else { return }
		zoom(min(room.width / size.width, room.height / size.height, 1))
		diagram.scroll(.zero)
	}

	@objc private func exportPDF(_ sender: Any?) {
		let panel = NSSavePanel()
		panel.allowedContentTypes = [.pdf]
		panel.nameFieldStringValue = (target?.connection.name ?? Strings.migrations.title).replacingOccurrences(of: "/", with: "-") + ".pdf"
		panel.beginSheetModal(for: window) { [weak self] response in
			guard let self, response == .OK, let url = panel.url else { return }
			do { try diagram.pdf().write(to: url, options: .atomic) } catch { report(error) }
		}
	}
}

extension Project {
	/// A connection with tables is chosen, open or not.
	var hasTableDatabase: Bool { chosenDatabase.map { $0.connection.kind != .redis } ?? false }

	/// The diagram of a connection or of the migrations, the one shown already comes to the front.
	func showDiagram(of target: DatabaseTarget?) {
		if let diagramWindow, diagramWindow.target == target { return diagramWindow.window.makeKeyAndOrderFront(nil) }
		diagramWindow?.window.close()
		diagramWindow = TableDiagramWindow(target, project: self)
	}
}

extension DocumentWindow {
	/// Database › Table Diagram: of the chosen connection, without one of the migrations.
	@objc func showTableDiagram(_ sender: Any?) {
		guard let project else { return }
		project.showDiagram(of: project.hasTableDatabase ? project.chosenDatabase : nil)
	}

	/// The rows of a table in the SQL section.
	func showData(of table: SchemaTable, in target: DatabaseTarget) async throws {
		guard let project else { return }
		let session = try await project.databases.session(for: target)
		showQueryPanel()
		project.query.select(target)
		project.query.run(session.selectAll(from: table), on: target, editing: table)
	}
}
