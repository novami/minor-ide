import AppKit

/// Run › Profile File: the functions of a profile as a table to sort. A double click or Return opens one.
@MainActor
final class ProfileWindow: NSObject, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate {
	private static var open: [ProfileWindow] = []
	private static let columns = ["name", "own", "total", "calls", "place"]

	let window: NSWindow
	private let table = ResultsOutlineTable()
	private let profile: Profile
	private weak var project: Project?
	private var rows: [Profile.Function] = []

	init(_ profile: Profile, title: String, project: Project) {
		self.profile = profile
		self.project = project
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 560), styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		super.init()
		window.title = Strings.profile.title
		window.subtitle = title + "  ·  " + Self.time(profile.duration)
		window.isReleasedWhenClosed = false
		window.delegate = self
		let titles = [Strings.profile.function, Strings.profile.own, Strings.profile.total, Strings.profile.calls, Strings.profile.place]
		for (at, id) in Self.columns.enumerated() where id != "calls" || profile.functions.contains(where: { $0.calls != nil }) {
			let column = NSTableColumn(identifier: .init(id))
			column.title = titles[at]
			column.width = [320, 110, 110, 80, 200][at]
			column.sortDescriptorPrototype = NSSortDescriptor(key: id, ascending: id == "name" || id == "place")
			if (1...3).contains(at) { column.headerCell.alignment = .right }
			table.addTableColumn(column)
		}
		table.dataSource = self
		table.delegate = self
		table.usesAlternatingRowBackgroundColors = true
		table.target = self
		table.doubleAction = #selector(openSelected(_:))
		table.onReturn = { [weak self] in self?.openSelected(nil) }
		table.setAccessibilityLabel(Strings.profile.title)
		table.sortDescriptors = [NSSortDescriptor(key: "own", ascending: false)]
		sort()
		let scroll = NSScrollView()
		scroll.documentView = table
		scroll.hasVerticalScroller = true
		scroll.hasHorizontalScroller = true
		scroll.autohidesScrollers = true
		window.contentView = scroll
		window.center()
		window.makeKeyAndOrderFront(nil)
		window.makeFirstResponder(table)
		Self.open.append(self)
	}

	func windowWillClose(_ notification: Notification) { Self.open.removeAll { $0 === self } }

	private static func time(_ seconds: Double) -> String {
		seconds >= 1 ? seconds.formatted(.number.precision(.fractionLength(2))) + " s" : (seconds * 1000).formatted(.number.precision(.fractionLength(seconds < 0.01 ? 2 : 1))) + " ms"
	}

	private func place(_ function: Profile.Function) -> String {
		function.file.map { ($0 as NSString).lastPathComponent + ":" + String(function.line) } ?? ""
	}

	private func sort() {
		let order = table.sortDescriptors.first, key = order?.key ?? "own", ascending = order?.ascending ?? false
		rows = profile.functions.sorted { a, b in
			let (a, b) = ascending ? (a, b) : (b, a)
			return switch key {
			case "name": a.name.localizedStandardCompare(b.name) == .orderedAscending
			case "place": place(a).localizedStandardCompare(place(b)) == .orderedAscending
			case "total": (a.total, a.own) < (b.total, b.own)
			case "calls": (a.calls ?? 0) < (b.calls ?? 0)
			default: (a.own, a.total) < (b.own, b.total)
			}
		}
		table.reloadData()
	}

	func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

	func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) { sort() }

	func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
		guard let id = tableColumn?.identifier else { return nil }
		let cell = tableView.makeView(withIdentifier: id, owner: self) as? NSTableCellView ?? Self.cell(id)
		let function = rows[row], whole = max(profile.duration, .leastNonzeroMagnitude)
		func share(_ seconds: Double) -> String { Self.time(seconds) + "  " + (seconds / whole).formatted(.percent.precision(.fractionLength(1))) }
		cell.textField?.stringValue = switch id.rawValue {
		case "own": share(function.own)
		case "total": share(function.total)
		case "calls": function.calls.map { $0.formatted() } ?? ""
		case "place": place(function)
		default: function.name
		}
		cell.toolTip = id.rawValue == "place" ? function.file : id.rawValue == "name" ? function.name : nil
		return cell
	}

	private static func cell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
		let cell = NSTableCellView(), field = NSTextField(labelWithString: "")
		cell.identifier = id
		field.lineBreakMode = .byTruncatingMiddle
		field.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
		if ["own", "total", "calls"].contains(id.rawValue) { field.alignment = .right }
		field.translatesAutoresizingMaskIntoConstraints = false
		cell.addSubview(field)
		cell.textField = field
		NSLayoutConstraint.activate([
			field.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2), field.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
			field.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
		])
		return cell
	}

	@objc private func openSelected(_ sender: Any?) {
		guard rows.indices.contains(table.selectedRow), let path = rows[table.selectedRow].file, FileManager.default.fileExists(atPath: path) else { return NSSound.beep() }
		(NSApp.delegate as? AppDelegate)?.open(URL(fileURLWithPath: path), line: rows[table.selectedRow].line, from: project)
	}
}

/// A table that reports Return.
final class ResultsOutlineTable: NSTableView {
	var onReturn: (() -> Void)?

	override func keyDown(with event: NSEvent) {
		if event.charactersIgnoringModifiers == "\r" { onReturn?() } else { super.keyDown(with: event) }
	}
}

extension DocumentWindow {
	/// Run › Profile File: a PHP script under Xdebug, or the tests and benchmarks of a Go package.
	@objc func profileFile(_ sender: Any?) {
		guard let project, project.isTrusted, let url = document.url, saveBeforeRun(project) else { return }
		Task {
			let (login, environment) = await project.toolEnvironment()
			guard project.isTrusted, window.isVisible else { return }
			let isGo = url.pathExtension == "go", output = TemporaryFiles.url()
			var container: PHPContainer?
			if !isGo, project.phpService != nil {
				switch await project.phpContainer(login: login, environment: environment) {
				case .success(let found): container = found
				case .failure(let failure): return showRunProblem(failure.message)
				}
			}
			// A container writes into its own temporary folder.
			let remote = container.map { _ in "/tmp/" + output.lastPathComponent }
			let service = container
			switch ProjectRun.profile(url, root: project.url, output: remote.map { URL(fileURLWithPath: $0) } ?? output,
			                          which: { service != nil ? $0 : login.which($0) }) {
			case .failure(.notFound(let tool)): showRunProblem(Strings.run.notFound(tool: tool))
			case .failure: showRunProblem(Strings.run.notRunnable)
			case .success(var command):
				command.container = container
				guard let terminal = showTerminal() else { return }
				terminal.run(command.contained(), environment: environment) { [weak self, weak project] status in
					Task {
						let profile = await Task.detached(priority: .userInitiated) { () -> Profile? in
							defer { for file in [output, URL(fileURLWithPath: output.path + ".test")] { try? FileManager.default.removeItem(at: file) } }
							if let service, let remote {
								if status != nil { service.fetch(remote, to: output, environment: environment) }
								service.remove(remote, environment: environment)
							}
							guard status != nil else { return nil }
							return Self.read(output, go: isGo ? login.which("go") : nil, container: service, environment: environment)
						}.value
						// Closed meanwhile, or taken over by another run.
						guard let self, let project, status != nil else { return }
						if let profile { _ = ProfileWindow(profile, title: command.title, project: project) }
						else { self.showRunProblem(isGo ? Strings.profile.noGoProfile : Strings.profile.noXdebugProfile) }
					}
				}
				terminal.focus()
			}
		}
	}

	private nonisolated static func read(_ file: URL, go: String?, container: PHPContainer?, environment: [String: String]) -> Profile? {
		if let go {
			let text = ToolProcess.run(go, ["tool", "pprof", "-raw", file.path], environment: environment, timeout: 60)
			return text.flatMap { $0.status == 0 ? Profile.go(String(decoding: $0.stdout, as: UTF8.self)) : nil }
		}
		guard let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int, size <= Profile.maxSize,
		      let data = try? Data(contentsOf: file, options: .mappedIfSafe), var profile = Profile.cachegrind(data) else { return nil }
		if let container {
			profile.functions = profile.functions.map { one in
				Profile.Function(name: one.name, own: one.own, total: one.total, calls: one.calls, file: one.file.map(container.hostText), line: one.line)
			}
		}
		return profile
	}
}
