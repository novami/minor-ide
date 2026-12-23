import AppKit
import MinorUI

/// A merge, rebase or cherry-pick that stopped at a conflict: the bar with the way out of it, and
/// the commit that waits until nothing is in conflict.
extension GitPanel {
	/// What Git has not finished yet. A rebase picks commits too, so it goes first.
	enum Operation {
		case merge, rebase, cherryPick

		var title: String {
			switch self {
			case .merge: Strings.conflict.mergeOpen
			case .rebase: Strings.conflict.rebaseOpen
			case .cherryPick: Strings.conflict.cherryPickOpen
			}
		}

		var abort: String {
			switch self {
			case .merge: Strings.git.abortMerge
			case .rebase: Strings.rebase.abort
			case .cherryPick: Strings.cherryPick.abort
			}
		}
	}

	var operation: Operation? {
		isRebasing ? .rebase : isMerging ? .merge : isCherryPicking ? .cherryPick : nil
	}

	private var conflicts: [GitChange] { state.changes.filter { $0.kind == .conflicted } }

	func updateConflictBar(enabled: Bool) {
		let operation = operation, count = conflicts.count
		conflictBar.isHidden = !isRepository || operation == nil && count == 0
		guard !conflictBar.isHidden else { return }
		let rest = count > 0 ? Strings.conflict.fileCount(count: count)
			: operation == .rebase ? Strings.conflict.allResolved : Strings.conflict.finishWithCommit
		conflictBar.label.stringValue = [operation?.title, rest].compactMap(\.self).joined(separator: " ")
		conflictBar.next.title = count > 0 ? Strings.conflict.resolveMenu.withEllipsis : Strings.rebase.continueRebase
		conflictBar.next.isHidden = count == 0 && operation != .rebase
		conflictBar.abort.title = operation?.abort.withEllipsis ?? ""
		conflictBar.abort.isHidden = operation == nil
		conflictBar.next.isEnabled = enabled
		conflictBar.abort.isEnabled = enabled
	}

	/// The selected file in conflict, else the first one. A rebase without any goes on.
	@objc func conflictNext(_ sender: Any?) {
		if let change = selectedChanges.first(where: { $0.kind == .conflicted }) ?? conflicts.first {
			resolveConflict(change)
		} else if isRebasing {
			continueRebase(sender)
		}
	}

	/// Tells why nothing was committed and offers both ways on. False when nothing is in conflict.
	func refusesCommit() -> Bool {
		let paths = conflicts.map(\.path)
		guard !paths.isEmpty else { return false }
		explain(Strings.conflict.commitBlockedDetail(files: Self.list(paths)), button: Strings.conflict.resolveMenu.withEllipsis) { [weak self] in
			self?.conflictNext(nil)
		}
		return true
	}

	/// The files went into the commit with the markers of a conflict in them.
	func refuseMarkers(in paths: [String]) {
		guard let first = paths.first else { return }
		explain(Strings.conflict.markersLeft(files: Self.list(paths)), button: Strings.git.openFile) { [weak self] in
			guard let self, let root, let app = NSApp.delegate as? AppDelegate else { return }
			app.open(root.appendingPathComponent(first), from: project)
		}
	}

	private func explain(_ detail: String, button: String, then command: @escaping () -> Void) {
		guard let window = view.window else { return }
		let operation = operation
		let alert = NSAlert()
		alert.messageText = Strings.conflict.commitBlocked
		alert.informativeText = detail + (operation.map { "\n\n" + Strings.conflict.abortHint(command: $0.abort) } ?? "")
		alert.addButton(withTitle: button)
		alert.addButton(withTitle: Strings.common.cancel)
		if let operation { alert.addButton(withTitle: operation.abort.withEllipsis) }
		alert.beginSheetModal(for: window) { [weak self] response in
			switch response {
			case .alertFirstButtonReturn: command()
			case .alertThirdButtonReturn: self?.abortOperation(nil)
			default: break
			}
		}
	}

	/// The first files, one on a line.
	private static func list(_ paths: [String]) -> String {
		paths.prefix(10).joined(separator: "\n") + (paths.count > 10 ? "\n…" : "")
	}
}

/// What is not finished, with the button that goes on and the one that gives it up.
final class ConflictBar: NSBox {
	let label = NSTextField(wrappingLabelWithString: "")
	let next = NSButton(title: "", target: nil, action: nil)
	let abort = NSButton(title: "", target: nil, action: nil)

	init() {
		super.init(frame: .zero)
		boxType = .custom
		titlePosition = .noTitle
		borderWidth = 0
		cornerRadius = 6
		fillColor = .systemOrange.withAlphaComponent(0.18)
		contentViewMargins = .zero
		label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
		label.isSelectable = false
		label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		for button in [next, abort] {
			button.controlSize = .small
			button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
		}
		let buttons = NSStackView(views: [next, abort])
		buttons.spacing = 6
		let content = NSStackView(views: [label, buttons])
		content.orientation = .vertical
		content.alignment = .leading
		content.spacing = 6
		content.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
		content.translatesAutoresizingMaskIntoConstraints = false
		let area = NSView()
		contentView = area
		area.addSubview(content)
		NSLayoutConstraint.activate([
			content.topAnchor.constraint(equalTo: area.topAnchor),
			content.leadingAnchor.constraint(equalTo: area.leadingAnchor),
			content.trailingAnchor.constraint(equalTo: area.trailingAnchor),
			content.bottomAnchor.constraint(equalTo: area.bottomAnchor),
			buttons.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -8),
		])
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) { fatalError("not supported") }
}
