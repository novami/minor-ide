import AppKit

/// How every unified diff of the app looks: line numbers on the left, added rows green and
/// removed rows red across the whole width of a `DiffTextView`, the changed words darker.
enum DiffText {
	enum Kind { case plain, note, file, hunk, added, removed }

	struct Line {
		var text: String
		var kind: Kind
		/// Line numbers in the old and the new file, only inside a hunk.
		var old: Int?
		var new: Int?
	}

	/// The width the line numbers take left of the text.
	static let numberWidth: CGFloat = 76

	/// A line with numbers is indented past them, with tab stops of four characters. The
	/// default stops would swallow a leading tab.
	private static let numbered: NSParagraphStyle = {
		let style = NSMutableParagraphStyle()
		style.firstLineHeadIndent = numberWidth
		style.headIndent = numberWidth
		let character = ("0" as NSString).size(withAttributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)]).width
		style.tabStops = (1...60).map { NSTextTab(textAlignment: .left, location: numberWidth + character * CGFloat(4 * $0)) }
		return style
	}()

	/// The output of `git show` or `git stash show`. The technical header of a file is left
	/// out in favor of its name. Only lines inside a hunk count as added or removed, so a
	/// list in a commit message stays plain.
	static func patch(_ patch: String) -> NSAttributedString {
		var lines: [Line] = []
		var inFile = false, inHunk = false
		var old: Int?, new: Int?
		for raw in patch.split(separator: "\n", omittingEmptySubsequences: false) {
			if raw.hasPrefix("diff --") {
				(inFile, inHunk) = (true, false)
				lines.append(Line(text: fileName(raw), kind: .file))
			} else if raw.hasPrefix("@@") {
				inHunk = true
				(old, new) = starts(raw)
				lines.append(Line(text: String(raw), kind: .hunk))
			} else if inHunk {
				if raw.hasPrefix("+") {
					lines.append(Line(text: String(raw), kind: .added, new: new))
					new? += 1
				} else if raw.hasPrefix("-") {
					lines.append(Line(text: String(raw), kind: .removed, old: old))
					old? += 1
				} else if raw.hasPrefix("\\") {
					lines.append(Line(text: String(raw), kind: .note))
				} else if raw.isEmpty {
					lines.append(Line(text: "", kind: .plain))
				} else {
					lines.append(Line(text: String(raw), kind: .plain, old: old, new: new))
					old? += 1
					new? += 1
				}
			} else if !inFile {
				lines.append(Line(text: String(raw), kind: .plain))
			} else if !["index ", "--- ", "+++ ", "similarity index", "rename from", "rename to"].contains(where: { raw.hasPrefix($0) }) {
				lines.append(Line(text: String(raw), kind: .note))
			}
		}
		return render(lines)
	}

	/// "diff --git a/old b/new" as "new", or "old → new" for a rename.
	static func fileName(_ header: Substring) -> String {
		guard header.hasPrefix("diff --git a/"), let split = header.range(of: " b/") else {
			return String(header.split(separator: " ", maxSplits: 2).last ?? header)
		}
		let old = header[header.index(header.startIndex, offsetBy: 13)..<split.lowerBound], new = header[split.upperBound...]
		return old == new ? String(new) : "\(old) → \(new)"
	}

	/// The first line numbers of "@@ -3,5 +4,6 @@". A combined diff of a merge has none.
	static func starts(_ header: Substring) -> (Int?, Int?) {
		let parts = header.split(separator: " ")
		guard parts.count > 2, parts[0] == "@@" else { return (nil, nil) }
		// A start near Int.max would overflow the line counters, so a huge one is not a number.
		func number(_ part: Substring) -> Int? { Int(part.dropFirst().prefix { $0 != "," }).flatMap { $0 < 1 << 40 ? $0 : nil } }
		return (number(parts[1]), number(parts[2]))
	}

	static func render(_ lines: [Line]) -> NSAttributedString {
		let text = NSMutableAttributedString()
		var starts: [Int] = []
		for line in lines {
			starts.append(text.length)
			text.append(attributed(line))
		}
		// A run of removed lines followed by added ones: mark what differs in each pair.
		var i = 0
		while i < lines.count {
			guard lines[i].kind == .removed else { i += 1; continue }
			var middle = i
			while middle < lines.count, lines[middle].kind == .removed { middle += 1 }
			var end = middle
			while end < lines.count, lines[end].kind == .added { end += 1 }
			for k in 0..<min(middle - i, end - middle) {
				markWords(in: text, lines[i + k], at: starts[i + k], lines[middle + k], at: starts[middle + k])
			}
			i = end
		}
		return text
	}

	/// The line as displayed: inside a hunk without its "+", "-" or space, the color and the
	/// numbers tell it.
	private static func shown(_ line: Line) -> String {
		line.old != nil || line.new != nil ? String(line.text.dropFirst()) : line.text
	}

	private static func markWords(in text: NSMutableAttributedString, _ old: Line, at oldStart: Int, _ new: Line, at newStart: Int) {
		let a = String(old.text.dropFirst()), b = String(new.text.dropFirst())
		guard a.utf16.count < 2000, b.utf16.count < 2000 else { return }
		let words = SideBySide.changedRanges(a, b)
		// Lines with little in common are not marked, the whole row says it already.
		let changed = words.old.reduce(0) { $0 + $1.count } + words.new.reduce(0) { $0 + $1.count }
		guard changed * 10 < (a.utf16.count + b.utf16.count) * 6 else { return }
		let skipped = old.old == nil && old.new == nil ? 1 : 0
		for (ranges, start, color) in [(words.old, oldStart, NSColor.systemRed), (words.new, newStart, .systemGreen)] {
			for range in ranges {
				text.addAttribute(.backgroundColor, value: color.withAlphaComponent(0.3),
				                  range: NSRange(location: start + skipped + range.lowerBound, length: range.count))
			}
		}
	}

	private static func attributed(_ line: Line) -> NSAttributedString {
		let kind = line.kind
		var attributes: [NSAttributedString.Key: Any] = [
			.font: NSFont.monospacedSystemFont(ofSize: 12, weight: kind == .file ? .bold : .regular),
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
		if line.old != nil || line.new != nil {
			attributes[.paragraphStyle] = numbered
			func column(_ number: Int?) -> String {
				let digits = number.map(String.init) ?? ""
				return String(repeating: " ", count: max(0, 5 - digits.count)) + digits
			}
			attributes[.diffNumbers] = column(line.old) + column(line.new)
		}
		return NSAttributedString(string: shown(line) + "\n", attributes: attributes)
	}
}

extension NSAttributedString.Key {
	/// The background of the whole row in a `DiffTextView`.
	static let diffRow = NSAttributedString.Key("MinorDiffRow")
	/// The line numbers a `DiffTextView` draws left of a line. They are not part of the text.
	static let diffNumbers = NSAttributedString.Key("MinorDiffNumbers")
}

/// A text view that paints the `diffRow` color of a line from edge to edge and its numbers.
final class DiffTextView: NSTextView {
	override func drawBackground(in rect: NSRect) {
		super.drawBackground(in: rect)
		guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else { return }
		let origin = textContainerOrigin
		let visible = layoutManager.glyphRange(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: textContainer)
		let numbers: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
		                                              .foregroundColor: NSColor.tertiaryLabelColor]
		let monospaced: [NSAttributedString.Key: Any] = numbers.merging([.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)]) { $1 }
		layoutManager.enumerateLineFragments(forGlyphRange: visible) { fragment, _, _, glyphs, _ in
			let index = layoutManager.characterIndexForGlyph(at: glyphs.location)
			let y = fragment.minY + origin.y
			if let color = textStorage.attribute(.diffRow, at: index, effectiveRange: nil) as? NSColor {
				color.setFill()
				NSRect(x: 0, y: y, width: self.bounds.width, height: fragment.height).fill(using: .sourceOver)
			}
			// A wrapped line has its numbers on the first row only.
			let startsLine = index == 0 || (textStorage.string as NSString).character(at: index - 1) == 10
			if startsLine, let label = textStorage.attribute(.diffNumbers, at: index, effectiveRange: nil) as? String {
				(label as NSString).draw(at: NSPoint(x: origin.x + 2, y: y + 1), withAttributes: monospaced)
			}
		}
	}
}
