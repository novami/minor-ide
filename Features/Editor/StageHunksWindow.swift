import AppKit

/// Include in Commit, a part at a time: the hunks of one file's change, to put into the
/// index or take out of it.
@MainActor
final class StageHunksWindow: NSObject, NSWindowDelegate {
	let window: NSWindow
	var onClose: (() -> Void)?
	/// Called after the index changed.
	var onChange: (() -> Void)?
	/// Called before the diff is read, false when the file in the editor could not be saved.
	var prepare: (() -> Bool)?
	private let root: URL
	private let path: String
	private let mode = NSSegmentedControl(labels: [Strings.hunks.notIncluded, Strings.hunks.included],
	                                      trackingMode: .selectOne, target: nil, action: nil)
	private let list = TopStackView()
	private let scroll = NSScrollView()
	private let emptyLabel = NSTextField(wrappingLabelWithString: Strings.hunks.none)
	private var current = GitHunks(preamble: Data(), hunks: [])
	private var token = 0
	private var busy = false

	private var staged: Bool { mode.selectedSegment == 1 }

	init(root: URL, path: String) {
		self.root = root
		self.path = path
		window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 620),
		                  styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		super.init()
		window.title = Strings.hunks.menu + " — " + (path as NSString).lastPathComponent
		window.isReleasedWhenClosed = false
		window.delegate = self
		mode.selectedSegment = 0
		mode.target = self
		mode.action = #selector(modeChanged(_:))
		mode.setAccessibilityLabel(Strings.hunks.menu)
		list.orientation = .vertical
		list.alignment = .leading
		list.spacing = 14
		list.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
		scroll.documentView = list
		scroll.hasVerticalScroller = true
		scroll.hasHorizontalScroller = true
		scroll.autohidesScrollers = true
		emptyLabel.textColor = .secondaryLabelColor
		emptyLabel.alignment = .center
		let content = NSView()
		for view in [mode, scroll, emptyLabel] as [NSView] {
			view.translatesAutoresizingMaskIntoConstraints = false
			content.addSubview(view)
		}
		list.translatesAutoresizingMaskIntoConstraints = false
		let clip = scroll.contentView
		NSLayoutConstraint.activate([
			mode.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
			mode.centerXAnchor.constraint(equalTo: content.centerXAnchor),
			scroll.topAnchor.constraint(equalTo: mode.bottomAnchor, constant: 10),
			scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
			scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
			scroll.bottomAnchor.constraint(equalTo: content.bottomAnchor),
			list.topAnchor.constraint(equalTo: clip.topAnchor),
			list.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
			list.widthAnchor.constraint(greaterThanOrEqualTo: clip.widthAnchor),
			emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
			emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
			emptyLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 420)
		])
		window.contentView = content
		window.center()
		reload()
		window.makeKeyAndOrderFront(nil)
	}

	func windowWillClose(_ notification: Notification) { onClose?() }

	func windowDidBecomeKey(_ notification: Notification) { if !busy, prepare?() ?? true { reload() } }

	@objc private func modeChanged(_ sender: Any?) { reload() }

	private func reload() {
		token += 1
		let current = token
		let (root, path, staged) = (root, path, staged)
		Task {
			guard let git = await ToolsModel.shared.gitTool() else { return }
			let result = await Task.detached(priority: .userInitiated) { git.hunks(of: path, staged: staged, in: root) }.value
			guard current == token else { return }
			if case .success(let hunks) = result { show(hunks) } else { show(GitHunks(preamble: Data(), hunks: [])) }
		}
	}

	private func show(_ hunks: GitHunks) {
		current = hunks
		for view in list.arrangedSubviews {
			list.removeArrangedSubview(view)
			view.removeFromSuperview()
		}
		emptyLabel.isHidden = !hunks.hunks.isEmpty
		for (index, hunk) in hunks.hunks.enumerated() { list.addArrangedSubview(row(hunk, index: index)) }
		scroll.contentView.scroll(to: .zero)
	}

	private func row(_ hunk: GitHunks.Hunk, index: Int) -> NSView {
		let title = NSTextField(labelWithString: hunk.header)
		title.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
		title.textColor = .secondaryLabelColor
		let button = NSButton(title: staged ? Strings.hunks.remove : Strings.hunks.include, target: self,
		                      action: #selector(apply(_:)))
		button.tag = index
		button.controlSize = .small
		button.bezelStyle = .push
		var views: [NSView] = [title, button]
		if GitHunks.split(hunk).count > 1 {
			let split = NSButton(title: Strings.hunks.split, target: self, action: #selector(split(_:)))
			split.tag = index
			split.controlSize = .small
			split.bezelStyle = .push
			views.append(split)
		}
		let header = NSStackView(views: views)
		header.spacing = 12
		let body = NSTextField(labelWithAttributedString: Self.text(hunk))
		body.isSelectable = true
		let box = NSStackView(views: [header, body])
		box.orientation = .vertical
		box.alignment = .leading
		box.spacing = 4
		return box
	}

	private static func text(_ hunk: GitHunks.Hunk) -> NSAttributedString {
		let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
		let text = NSMutableAttributedString()
		for data in hunk.body {
			let line = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
			var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
			switch line.first {
			case "-": attrs[.backgroundColor] = NSColor.systemRed.withAlphaComponent(0.18)
			case "+": attrs[.backgroundColor] = NSColor.systemGreen.withAlphaComponent(0.18)
			case "\\": attrs[.foregroundColor] = NSColor.secondaryLabelColor
			default: break
			}
			text.append(NSAttributedString(string: line + "\n", attributes: attrs))
		}
		return text
	}

	@objc private func split(_ sender: NSButton) {
		guard !busy else { return }
		let offset = scroll.contentView.bounds.origin
		show(current.splitting(at: sender.tag))
		// The parts take the place of the hunk, the list stays where it was.
		list.layoutSubtreeIfNeeded()
		scroll.contentView.scroll(to: offset)
	}

	@objc private func apply(_ sender: NSButton) {
		guard !busy, current.hunks.indices.contains(sender.tag), prepare?() ?? true else { return }
		busy = true
		let (root, hunks, hunk, staged) = (root, current, current.hunks[sender.tag], staged)
		Task {
			let git = await ToolsModel.shared.gitTool()
			let result = await Task.detached(priority: .userInitiated) {
				git?.apply(hunk, of: hunks, staged: staged, in: root)
			}.value
			busy = false
			if case .failure(let failure)? = result {
				let alert = NSAlert()
				alert.messageText = failure.message.isEmpty ? Strings.hunks.failed : failure.message
				alert.runModal()
			}
			onChange?()
			reload()
		}
	}
}

/// A stack that starts at the top of its scroll view, also when it is shorter than that.
private final class TopStackView: NSStackView {
	override var isFlipped: Bool { true }
}
