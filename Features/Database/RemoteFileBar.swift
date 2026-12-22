import AppKit

/// The header of an editor with a file of a server: where it is, whether the server has the
/// changes, and Upload, Compare and Reload.
@MainActor
final class RemoteFileBar: NSView {
	enum Action { case upload, compare, reload }

	private let place = NSTextField(labelWithString: "")
	private let status = NSTextField(labelWithString: "")
	private let spinner = NSProgressIndicator()
	private var buttons: [NSButton] = []
	private let onAction: (Action) -> Void

	init(onAction: @escaping (Action) -> Void) {
		self.onAction = onAction
		super.init(frame: .zero)
		wantsLayer = true
		buttons = [button("arrow.up.doc", Strings.server.upload, Strings.server.uploadHint, #selector(upload)),
		           button("doc.on.doc", Strings.compare.compare, Strings.server.compareHint, #selector(compare)),
		           button("arrow.clockwise", Strings.window.reload, Strings.server.reloadHint, #selector(reload))]
		let icon = NSImageView(image: .symbol("server.rack", nil))
		icon.contentTintColor = .secondaryLabelColor
		place.lineBreakMode = .byTruncatingMiddle
		place.setContentCompressionResistancePriority(.defaultLow - 1, for: .horizontal)
		status.font = .systemFont(ofSize: 12)
		status.lineBreakMode = .byTruncatingTail
		status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		spinner.style = .spinning
		spinner.controlSize = .small
		spinner.isDisplayedWhenStopped = false
		let spacer = NSView()
		spacer.setContentHuggingPriority(.init(1), for: .horizontal)
		let row = NSStackView(views: [icon, place, spacer, spinner, status] + buttons)
		row.spacing = 8
		let line = NSBox()
		line.boxType = .separator
		for view in [row, line] {
			view.translatesAutoresizingMaskIntoConstraints = false
			addSubview(view)
		}
		NSLayoutConstraint.activate([
			heightAnchor.constraint(equalToConstant: SQLConsoleBar.height),
			row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
			row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
			row.centerYAnchor.constraint(equalTo: centerYAnchor),
			line.leadingAnchor.constraint(equalTo: leadingAnchor),
			line.trailingAnchor.constraint(equalTo: trailingAnchor),
			line.bottomAnchor.constraint(equalTo: bottomAnchor),
		])
		setAccessibilityRole(.toolbar)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }

	private func button(_ symbol: String, _ title: String, _ tip: String, _ action: Selector) -> NSButton {
		let button = NSButton(title: title, image: .symbol(symbol, title), target: self, action: action)
		button.bezelStyle = .texturedRounded
		button.imagePosition = .imageLeading
		button.toolTip = tip
		return button
	}

	override var wantsUpdateLayer: Bool { true }

	override func updateLayer() {
		effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor }
	}

	func show(path: String, server: RemoteServer?, activity: RemoteFiles.Activity, hasChanges: Bool) {
		let production = server?.production == true
		let name = (server?.name ?? Strings.server.serverRemoved) + (production ? " — " + Strings.savedList.production : "")
		place.stringValue = name + "  " + path
		place.textColor = production ? .systemRed : .labelColor
		place.toolTip = path
		setAccessibilityLabel(place.stringValue)
		let isWorking = activity == .working
		if isWorking { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
		let (text, color): (String, NSColor) = switch activity {
		case .working: (Strings.common.running, .secondaryLabelColor)
		case .failed(let words): (words.replacingOccurrences(of: "\n", with: " "), .systemRed)
		case _ where hasChanges: (Strings.server.notUploaded, .systemOrange)
		case .uploaded(let date): (Strings.server.uploadedAt(time: date.formatted(date: .omitted, time: .shortened)), .secondaryLabelColor)
		case .idle: (Strings.server.noChanges, .secondaryLabelColor)
		}
		status.stringValue = text
		status.textColor = color
		status.toolTip = text
		for button in buttons { button.isEnabled = !isWorking && server != nil }
		buttons[0].isEnabled = buttons[0].isEnabled && hasChanges
		buttons[0].contentTintColor = hasChanges ? .controlAccentColor : nil
	}

	@objc private func upload() { onAction(.upload) }
	@objc private func compare() { onAction(.compare) }
	@objc private func reload() { onAction(.reload) }
}

extension DocumentWindow {
	@objc func remoteFilesChanged(_ notification: Notification) { panes.forEach(updateRemoteBar) }

	/// Shows the bar above a file of a server, and its state.
	func updateRemoteBar(_ pane: EditorPane) {
		guard let project, let copy = project.remoteFiles.copy(of: pane.document) else {
			pane.remoteBar?.isHidden = true
			return
		}
		let bar = pane.remoteBar ?? RemoteFileBar { [weak self, weak pane] action in
			guard let self, let pane, let files = self.project?.remoteFiles else { return }
			switch action {
			case .upload: Task { await files.upload(pane.document, in: self) }
			case .compare: files.compare(pane.document, in: self)
			case .reload: files.reload(pane.document, over: window)
			}
		}
		if pane.remoteBar == nil {
			pane.remoteBar = bar
			bar.setContentHuggingPriority(.required, for: .vertical)
			pane.view.insertArrangedSubview(bar, at: 0)
		}
		bar.isHidden = false
		bar.show(path: copy.path, server: project.remoteFiles.server(copy.server), activity: project.remoteFiles.activity(of: copy.file),
		         hasChanges: project.remoteFiles.hasChanges(pane.document))
	}

	/// File › Upload to Server…: a file of a server goes back there, a file of the project to its
	/// place on the server open in the Server section.
	@objc func uploadToServer(_ sender: Any?) {
		guard let project, let url = document.url else { return }
		if project.remoteFiles.copy(of: document) != nil {
			let doc = document
			Task { await project.remoteFiles.upload(doc, in: self) }
		} else {
			project.remoteFiles.uploadLocal(url, over: window)
		}
	}

	/// Asks before a file of a server closes with changes the server does not have. Without an
	/// upload they stay in the copy, which opens again with the file.
	func confirmUpload(_ doc: FileDocument, _ completion: @escaping (Bool) -> Void) {
		let alert = NSAlert()
		alert.messageText = Strings.server.uploadBeforeClosing(name: doc.url?.lastPathComponent ?? "")
		alert.informativeText = Strings.server.uploadLaterInfo
		alert.addButton(withTitle: Strings.server.upload)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.addButton(withTitle: Strings.server.uploadLater)
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard let self, let url = doc.url else { return completion(false) }
				switch response {
				case .alertFirstButtonReturn:
					Task { completion(await self.project?.remoteFiles.upload(doc, in: self) ?? false) }
				case .alertThirdButtonReturn: completion(!doc.isEdited || self.write(doc, to: url))
				default: completion(false)
				}
			}
		}
	}
}
