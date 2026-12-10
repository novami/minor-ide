import AppKit

/// How every unified diff of the app looks: added rows green, removed rows red, across
/// the whole width of a `DiffTextView`.
enum DiffText {
	enum Kind { case plain, note, file, hunk, added, removed }

	static func line(_ text: String, _ kind: Kind) -> NSAttributedString {
		let bold = kind == .file
		var attributes: [NSAttributedString.Key: Any] = [
			.font: NSFont.monospacedSystemFont(ofSize: 12, weight: bold ? .bold : .regular),
			.foregroundColor: kind == .note || kind == .hunk ? NSColor.secondaryLabelColor : .labelColor,
		]
		let row: NSColor? = switch kind {
		case .added: .systemGreen.withAlphaComponent(0.18)
		case .removed: .systemRed.withAlphaComponent(0.18)
		case .hunk: .systemBlue.withAlphaComponent(0.1)
		case .file: .systemGray.withAlphaComponent(0.18)
		case .plain, .note: nil
		}
		attributes[.diffRow] = row
		return NSAttributedString(string: text + "\n", attributes: attributes)
	}

	/// The output of `git show` or `git stash show`. Only lines inside a hunk count as added
	/// or removed, so a list in a commit message stays plain.
	static func patch(_ patch: String) -> NSAttributedString {
		let text = NSMutableAttributedString()
		var inFile = false, inHunk = false
		for raw in patch.split(separator: "\n", omittingEmptySubsequences: false) {
			let kind: Kind
			if raw.hasPrefix("diff --") {
				(inFile, inHunk, kind) = (true, false, .file)
			} else if raw.hasPrefix("@@") {
				(inHunk, kind) = (true, .hunk)
			} else if inHunk {
				kind = raw.hasPrefix("+") ? .added : raw.hasPrefix("-") ? .removed : raw.hasPrefix("\\") ? .note : .plain
			} else {
				kind = inFile ? .note : .plain
			}
			text.append(line(String(raw), kind))
		}
		return text
	}
}

extension NSAttributedString.Key {
	/// The background of the whole row in a `DiffTextView`.
	static let diffRow = NSAttributedString.Key("MinorDiffRow")
}

/// A text view that paints the `diffRow` color of a line from edge to edge.
final class DiffTextView: NSTextView {
	override func drawBackground(in rect: NSRect) {
		super.drawBackground(in: rect)
		guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else { return }
		let origin = textContainerOrigin
		let visible = layoutManager.glyphRange(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: textContainer)
		layoutManager.enumerateLineFragments(forGlyphRange: visible) { fragment, _, _, glyphs, _ in
			let index = layoutManager.characterIndexForGlyph(at: glyphs.location)
			guard let color = textStorage.attribute(.diffRow, at: index, effectiveRange: nil) as? NSColor else { return }
			color.setFill()
			NSRect(x: 0, y: fragment.minY + origin.y, width: self.bounds.width, height: fragment.height).fill(using: .sourceOver)
		}
	}
}
