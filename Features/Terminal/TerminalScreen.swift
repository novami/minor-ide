import Foundation

/// A cell color: the terminal's default, a palette index (0–255) or true color.
struct TerminalColor: Equatable {
	private(set) var raw: UInt32 = 0

	static let `default` = TerminalColor()
	static func indexed(_ i: Int) -> TerminalColor { TerminalColor(raw: 0x0100_0000 | UInt32(i & 0xFF)) }
	static func rgb(_ r: Int, _ g: Int, _ b: Int) -> TerminalColor {
		TerminalColor(raw: 0x0200_0000 | UInt32(r & 0xFF) << 16 | UInt32(g & 0xFF) << 8 | UInt32(b & 0xFF))
	}

	var isDefault: Bool { raw == 0 }
	var paletteIndex: Int? { raw >> 24 == 1 ? Int(raw & 0xFF) : nil }
	var components: (r: Int, g: Int, b: Int)? {
		raw >> 24 == 2 ? (Int(raw >> 16 & 0xFF), Int(raw >> 8 & 0xFF), Int(raw & 0xFF)) : nil
	}
}

struct CellFlags: OptionSet {
	let rawValue: UInt16
	static let bold = CellFlags(rawValue: 1)
	static let dim = CellFlags(rawValue: 2)
	static let italic = CellFlags(rawValue: 4)
	static let underline = CellFlags(rawValue: 8)
	static let inverse = CellFlags(rawValue: 16)
	static let strike = CellFlags(rawValue: 32)
	static let hidden = CellFlags(rawValue: 64)
	/// The first half of a double-width character. Its second half has scalar 0.
	static let wide = CellFlags(rawValue: 128)
}

struct Cell: Equatable {
	var scalar: UInt32 = 32
	var fg = TerminalColor.default
	var bg = TerminalColor.default
	var flags: CellFlags = []

	var isBlank: Bool { scalar == 32 && bg.isDefault && flags.isEmpty }
}

struct TerminalLine {
	var cells: [Cell]
	/// The text goes on in the next line (it wrapped at the margin), so copying joins them.
	var wrapped = false
}

/// Lines that scrolled out of the top, oldest dropped first. Trailing blanks are not kept.
private struct Scrollback {
	private var items: [TerminalLine] = []
	private var head = 0
	let limit: Int
	/// Lines ever added, so a position stays valid while old lines drop.
	private(set) var added = 0

	init(limit: Int) { self.limit = limit }

	var count: Int { items.count - head }
	subscript(i: Int) -> TerminalLine { items[head + i] }

	/// Keeps a compact copy: trailing blanks are not kept, except in a wrapped line, which keeps
	/// its width so that joining it with the next one needs every cell.
	mutating func append(_ line: TerminalLine) {
		var end = line.cells.count
		if !line.wrapped { while end > 0, line.cells[end - 1].isBlank { end -= 1 } }
		items.append(TerminalLine(cells: Array(line.cells[..<end]), wrapped: line.wrapped))
		added += 1
		guard count > limit else { return }
		head += 1
		if head >= 1024, head * 2 > items.count {
			items.removeFirst(head)
			head = 0
		}
	}

	mutating func removeAll() {
		items = []
		head = 0
	}
}

/// A position in the text: `line` counts from the oldest line still kept, `added` lines so far
/// being its origin, so it stays valid while the scrollback drops lines.
struct TerminalPosition: Comparable {
	var line: Int
	var col: Int
	static func < (a: Self, b: Self) -> Bool { (a.line, a.col) < (b.line, b.col) }
}

enum MouseMode { case off, press, drag }

/// The grid of cells, the cursor and the modes of one terminal. `TerminalParser` drives it.
final class TerminalScreen {
	private(set) var cols: Int
	private(set) var rows: Int
	private(set) var grid: [TerminalLine] = []
	private var scrollback = Scrollback(limit: 5000)
	/// The main screen's lines while the alternate one is shown.
	private var mainGrid: [TerminalLine]?

	struct Cursor {
		var x = 0
		var y = 0
		var pen = Cell()
		var wrapPending = false
		var originMode = false
		var g0Graphics = false
		var g1Graphics = false
		var shifted = false
		var graphicsActive: Bool { shifted ? g1Graphics : g0Graphics }
	}

	var cursor = Cursor()
	private var savedCursor = Cursor()
	private var joinNext = false
	private var scrollTop = 0
	private var scrollBottom: Int
	private var tabs: [Bool]

	private(set) var isAlternate = false
	var autoWrap = true
	var insertMode = false
	var cursorKeysApplication = false
	var cursorVisible = true
	var bracketedPaste = false
	var focusReporting = false
	var mouse = MouseMode.off
	var sgrMouse = false
	/// 0 block, 1 underline, 2 bar.
	var cursorShape = 0
	var cursorBlinks = true

	/// Rows changed since the view last looked (`dirtyHi` is -1 for none).
	private var dirtyLo = Int.max
	private var dirtyHi = -1
	private var allDirty = true
	/// Called with a program's request to set the window title and with its queries' answers.
	var onTitle: ((String) -> Void)?
	var onReply: (([UInt8]) -> Void)?
	var onBell: (() -> Void)?
	/// Called when the scrollback gained a line (the view keeps what it shows steady).
	var onScrollbackGrew: (() -> Void)?

	init(cols: Int, rows: Int) {
		self.cols = max(cols, 1)
		self.rows = max(rows, 1)
		scrollBottom = self.rows - 1
		tabs = Self.defaultTabs(self.cols)
		grid = (0..<self.rows).map { _ in blankLine() }
	}

	// MARK: Reading

	/// Lines that can be shown: the scrollback and the grid.
	var lineCount: Int { scrollback.count + rows }
	var scrollbackCount: Int { scrollback.count }
	/// The absolute number of the oldest kept line.
	private var base: Int { scrollback.added - scrollback.count }

	func line(at index: Int) -> TerminalLine {
		index < scrollback.count ? scrollback[index] : grid[index - scrollback.count]
	}

	func position(line index: Int, col: Int) -> TerminalPosition { TerminalPosition(line: base + index, col: col) }
	func index(of position: TerminalPosition) -> Int { position.line - base }

	func takeDirty() -> (range: ClosedRange<Int>?, all: Bool) {
		defer { dirtyLo = Int.max; dirtyHi = -1; allDirty = false }
		return (dirtyHi >= 0 ? dirtyLo...dirtyHi : nil, allDirty)
	}

	private func touch(_ row: Int) {
		if row < dirtyLo { dirtyLo = row }
		if row > dirtyHi { dirtyHi = row }
	}

	private func touchAll() { allDirty = true }

	/// The text between two positions. Trailing blanks go, and so does the line break of a wrapped line.
	func text(from a: TerminalPosition, to b: TerminalPosition) -> String {
		let (start, end) = a <= b ? (a, b) : (b, a)
		let first = max(index(of: start), 0), last = min(index(of: end), lineCount - 1)
		guard first <= last else { return "" }
		var out = ""
		for i in first...last {
			let line = line(at: i)
			let from = index(of: start) == i ? start.col : 0
			let to = min(index(of: end) == i ? end.col : Int.max, line.cells.count - 1)
			var row = String.UnicodeScalarView()
			if from <= to { for c in from...to where line.cells[c].scalar != 0 { row.append(Self.scalar(line.cells[c].scalar)) } }
			var text = String(row)
			if i == last || !line.wrapped { while text.last == " " { text.removeLast() } }
			out += text
			if i < last, !line.wrapped { out += "\n" }
		}
		return out
	}

	/// The text of a line and the column of every UTF-16 unit of it (for searching and links).
	func rowText(_ index: Int) -> (text: String, columns: [Int]) {
		var text = String.UnicodeScalarView()
		var columns: [Int] = []
		for (col, cell) in line(at: index).cells.enumerated() where cell.scalar != 0 {
			let scalar = Self.scalar(cell.scalar)
			text.append(scalar)
			columns += Array(repeating: col, count: scalar.utf16.count)
		}
		return (String(text), columns)
	}

	/// Where the characters `range` of a line's text are.
	func span(of range: Range<String.Index>, in text: String, columns: [Int], line index: Int) -> (from: TerminalPosition, to: TerminalPosition) {
		let start = text.utf16.distance(from: text.startIndex, to: range.lowerBound)
		let last = max(text.utf16.distance(from: text.startIndex, to: range.upperBound) - 1, start)
		let cells = line(at: index).cells
		let end = columns[last] + (cells[columns[last]].flags.contains(.wide) ? 1 : 0)
		return (position(line: index, col: columns[start]), position(line: index, col: end))
	}

	/// Every place the query is in the text, smart case (a capital letter makes it case sensitive).
	func find(_ query: String, limit: Int = 10_000) -> [(from: TerminalPosition, to: TerminalPosition)] {
		guard !query.isEmpty else { return [] }
		let options: String.CompareOptions = query == query.lowercased() ? [.caseInsensitive] : []
		var found: [(TerminalPosition, TerminalPosition)] = []
		for i in 0..<lineCount {
			let (text, columns) = rowText(i)
			var from = text.startIndex
			while found.count < limit, let r = text.range(of: query, options: options, range: from..<text.endIndex) {
				found.append(span(of: r, in: text, columns: columns, line: i))
				from = r.upperBound
			}
		}
		return found
	}

	static func scalar(_ v: UInt32) -> Unicode.Scalar { Unicode.Scalar(v) ?? "\u{FFFD}" }

	// MARK: Size

	func resize(cols newCols: Int, rows newRows: Int) {
		let newCols = max(newCols, 1), newRows = max(newRows, 1)
		guard newCols != cols || newRows != rows else { return }
		if newCols != cols, !isAlternate { reflow(to: newCols, rows: newRows) } else { truncate(cols: newCols, rows: newRows) }
	}

	/// The alternate screen and a change of rows only: lines are cut or padded, nothing is rewrapped.
	private func truncate(cols newCols: Int, rows newRows: Int) {
		for i in grid.indices {
			if newCols < grid[i].cells.count { grid[i].cells.removeLast(grid[i].cells.count - newCols) } else {
				grid[i].cells += Array(repeating: Cell(), count: newCols - grid[i].cells.count)
			}
		}
		if newRows < rows {
			// The lines above the cursor go to the scrollback, below it are dropped.
			let overflow = rows - newRows
			let fromTop = min(overflow, max(cursor.y - newRows + 1, 0))
			for _ in 0..<fromTop {
				if !isAlternate { scrollback.append(grid[0]) }
				grid.removeFirst()
			}
			grid.removeLast(overflow - fromTop)
			cursor.y -= fromTop
			if fromTop > 0 { onScrollbackGrew?() }
		} else {
			grid += (rows..<newRows).map { _ in TerminalLine(cells: Array(repeating: Cell(), count: newCols)) }
		}
		if var main = mainGrid {
			main = main.map { fitted($0, to: newCols) }
			while main.count < newRows { main.append(TerminalLine(cells: Array(repeating: Cell(), count: newCols))) }
			main.removeLast(main.count - newRows)
			mainGrid = main
		}
		cols = newCols
		rows = newRows
		scrollTop = 0
		scrollBottom = rows - 1
		cursor.x = min(cursor.x, cols - 1)
		cursor.y = min(max(cursor.y, 0), rows - 1)
		cursor.wrapPending = false
		tabs = Self.defaultTabs(cols)
		touchAll()
	}

	/// A change of columns in the main screen: the text is wrapped again at the new width (lines
	/// that wrapped at the margin are joined first), so narrowing the terminal and widening it
	/// again loses nothing. The cursor stays on the same character.
	private func reflow(to newCols: Int, rows newRows: Int) {
		let cursorIndex = scrollback.count + cursor.y
		var lastRow = cursor.y
		for r in stride(from: rows - 1, to: cursor.y, by: -1) where !grid[r].cells.allSatisfy(\.isBlank) {
			lastRow = r
			break
		}
		// Logical lines: the cells of a wrapped line and its continuations, without the second halves of wide characters.
		var logical: [[Cell]] = []
		var current: [Cell] = []
		var cursorLogical = -1, cursorUnit = 0
		for i in 0...(scrollback.count + lastRow) {
			let line = line(at: i)
			if i == cursorIndex {
				cursorLogical = logical.count
				cursorUnit = current.count + line.cells.prefix(cursor.x).filter { $0.scalar != 0 }.count
			}
			current += line.cells.filter { $0.scalar != 0 }
			if !line.wrapped || i == scrollback.count + lastRow {
				// Trailing blanks go, but not the ones the cursor stands in.
				let keep = logical.count == cursorLogical ? cursorUnit : 0
				while current.count > keep, current.last?.isBlank == true { current.removeLast() }
				if current.count < keep { current += Array(repeating: Cell(), count: keep - current.count) }
				logical.append(current)
				current = []
			}
		}
		var out: [TerminalLine] = []
		var row: [Cell] = []
		var cursorRow = 0, cursorCol = 0
		func finish(wrapped: Bool) {
			row += Array(repeating: Cell(), count: newCols - row.count)
			out.append(TerminalLine(cells: row, wrapped: wrapped))
			row = []
		}
		for (n, units) in logical.enumerated() {
			for (u, unit) in units.enumerated() {
				let wide = unit.flags.contains(.wide) && newCols > 1
				if row.count + (wide ? 2 : 1) > newCols { finish(wrapped: true) }
				if n == cursorLogical, u == cursorUnit { (cursorRow, cursorCol) = (out.count, row.count) }
				var unit = unit
				if !wide { unit.flags.remove(.wide) }
				row.append(unit)
				if wide { row.append(Cell(scalar: 0, fg: unit.fg, bg: unit.bg)) }
			}
			if n == cursorLogical, cursorUnit >= units.count {
				if row.count >= newCols { finish(wrapped: true) }
				(cursorRow, cursorCol) = (out.count, row.count)
			}
			finish(wrapped: false)
		}
		let start = min(max(out.count - newRows, 0), cursorRow)
		scrollback.removeAll()
		for line in out[..<start] { scrollback.append(line) }
		grid = Array(out[start..<min(start + newRows, out.count)])
		cols = newCols
		rows = newRows
		while grid.count < newRows { grid.append(blankLine()) }
		cursor.x = min(cursorCol, cols - 1)
		cursor.y = min(cursorRow - start, rows - 1)
		finishResize()
		onScrollbackGrew?()
	}

	private func finishResize() {
		scrollTop = 0
		scrollBottom = rows - 1
		cursor.wrapPending = false
		savedCursor.x = min(savedCursor.x, cols - 1)
		savedCursor.y = min(savedCursor.y, rows - 1)
		tabs = Self.defaultTabs(cols)
		touchAll()
	}

	private func fitted(_ line: TerminalLine, to width: Int) -> TerminalLine {
		var line = line
		if width < line.cells.count { line.cells.removeLast(line.cells.count - width) } else {
			line.cells += Array(repeating: Cell(), count: width - line.cells.count)
		}
		return line
	}

	private static func defaultTabs(_ cols: Int) -> [Bool] { (0..<cols).map { $0 % 8 == 0 } }

	private func blankLine() -> TerminalLine {
		var blank = Cell()
		blank.bg = cursor.pen.bg
		return TerminalLine(cells: Array(repeating: blank, count: cols))
	}

	// MARK: Printing

	static func width(of v: UInt32) -> Int {
		if v < 0x300 { return v < 0x20 || (v >= 0x7F && v < 0xA0) ? 0 : 1 }
		guard let s = Unicode.Scalar(v) else { return 1 }
		switch s.properties.generalCategory {
		case .nonspacingMark, .enclosingMark: return 0
		case .format: return v == 0xAD ? 1 : 0
		default: break
		}
		switch v {
		case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF, 0xA000...0xA4CF,
		     0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6, 0x20000...0x3FFFD:
			return 2
		default:
			return s.properties.isEmojiPresentation ? 2 : 1
		}
	}

	/// DEC special graphics (line drawing), `ESC ( 0`.
	private static let graphics: [UInt32] = Array("◆▒␉␌␍␊°±␤␋┘┐┌└┼⎺⎻─⎼⎽├┤┴┬│≤≥π≠£·".unicodeScalars.map(\.value))

	/// Printable ASCII, a whole run at a time: the common case, kept away from the general `put`.
	func printASCII(_ bytes: UnsafeBufferPointer<UInt8>) {
		var i = 0
		while i < bytes.count {
			// Anything unusual takes the general path one character at a time.
			guard !cursor.wrapPending, !insertMode, !cursor.graphicsActive, cursor.x < cols else {
				put(UInt32(bytes[i]))
				i += 1
				continue
			}
			let count = min(cols - cursor.x, bytes.count - i)
			let pen = cursor.pen
			var written = 0
			let x = cursor.x
			grid[cursor.y].cells.withUnsafeMutableBufferPointer { cells in
				while written < count {
					let old = cells[x + written]
					if old.scalar == 0 || old.flags.contains(.wide) { break } // overwriting half of a wide character
					var cell = pen
					cell.scalar = UInt32(bytes[i + written])
					cells[x + written] = cell
					written += 1
				}
			}
			guard written > 0 else {
				put(UInt32(bytes[i]))
				i += 1
				continue
			}
			touch(cursor.y)
			i += written
			cursor.x += written
			if cursor.x >= cols {
				cursor.x = cols - 1
				cursor.wrapPending = autoWrap
			}
		}
	}

	func put(_ value: UInt32) {
		var value = value
		if cursor.graphicsActive, (0x60...0x7E).contains(value) { value = Self.graphics[Int(value) - 0x60] }
		let w = min(Self.width(of: value), cols) // nothing is double width in a one column terminal
		// A zero width joiner glues the next character (family emoji) to the previous cell.
		if joinNext {
			joinNext = false
			return
		}
		if value == 0x200D { joinNext = true }
		if w == 0 { return combine(value) }
		if cursor.wrapPending {
			cursor.wrapPending = false
			grid[cursor.y].wrapped = true
			cursor.x = 0
			lineFeed()
		}
		if w == 2, cursor.x == cols - 1 {
			guard autoWrap else { return }
			clearHalf(at: cursor.x)
			grid[cursor.y].cells[cursor.x] = Cell(bg: cursor.pen.bg)
			grid[cursor.y].wrapped = true
			cursor.x = 0
			lineFeed()
		}
		if insertMode { insertChars(w) }
		clearHalf(at: cursor.x)
		if w == 2 { clearHalf(at: cursor.x + 1) }
		var cell = cursor.pen
		cell.scalar = value
		if w == 2 {
			cell.flags.insert(.wide)
			grid[cursor.y].cells[cursor.x + 1] = Cell(scalar: 0, fg: cell.fg, bg: cell.bg)
		}
		grid[cursor.y].cells[cursor.x] = cell
		touch(cursor.y)
		cursor.x += w
		if cursor.x >= cols {
			cursor.x = cols - 1
			cursor.wrapPending = autoWrap
		}
	}

	/// Overwriting half of a double-width character blanks the other half.
	private func clearHalf(at x: Int) {
		guard x < cols else { return }
		let cell = grid[cursor.y].cells[x]
		if cell.flags.contains(.wide), x + 1 < cols { grid[cursor.y].cells[x + 1] = Cell() }
		if cell.scalar == 0, x > 0 { grid[cursor.y].cells[x - 1] = Cell() }
	}

	/// A combining mark joins the character before it when they compose to one character, else it is dropped.
	private func combine(_ mark: UInt32) {
		var x = cursor.wrapPending ? cursor.x : cursor.x - 1
		if x > 0, grid[cursor.y].cells[x].scalar == 0 { x -= 1 }
		guard x >= 0, grid[cursor.y].cells[x].scalar > 32, let m = Unicode.Scalar(mark) else { return }
		var s = String(Self.scalar(grid[cursor.y].cells[x].scalar))
		s.unicodeScalars.append(m)
		let composed = s.precomposedStringWithCanonicalMapping.unicodeScalars
		guard composed.count == 1, let first = composed.first else { return }
		grid[cursor.y].cells[x].scalar = first.value
		touch(cursor.y)
	}

	// MARK: Movement

	func lineFeed() {
		if cursor.y == scrollBottom { scroll(up: 1) } else if cursor.y < rows - 1 { cursor.y += 1 }
	}

	func reverseIndex() {
		if cursor.y == scrollTop { scroll(down: 1) } else if cursor.y > 0 { cursor.y -= 1 }
	}

	func carriageReturn() {
		cursor.x = 0
		cursor.wrapPending = false
	}

	func backspace() {
		if cursor.x > 0 { cursor.x -= 1 }
		cursor.wrapPending = false
	}

	func tab(_ count: Int = 1) {
		cursor.wrapPending = false
		for _ in 0..<min(count, cols) {
			repeat { cursor.x += 1 } while cursor.x < cols - 1 && !tabs[cursor.x]
			cursor.x = min(cursor.x, cols - 1)
		}
	}

	func backTab(_ count: Int = 1) {
		cursor.wrapPending = false
		for _ in 0..<min(count, cols) {
			repeat { cursor.x -= 1 } while cursor.x > 0 && !tabs[cursor.x]
			cursor.x = max(cursor.x, 0)
		}
	}

	func setTab() { tabs[cursor.x] = true }

	func clearTabs(all: Bool) {
		if all { tabs = Array(repeating: false, count: cols) } else { tabs[cursor.x] = false }
	}

	/// Moves to a column and row (0-based, relative to the scroll region in origin mode).
	func moveTo(row: Int, col: Int) {
		cursor.wrapPending = false
		cursor.x = min(max(col, 0), cols - 1)
		if cursor.originMode {
			cursor.y = min(max(row + scrollTop, scrollTop), scrollBottom)
		} else {
			cursor.y = min(max(row, 0), rows - 1)
		}
	}

	func move(dx: Int, dy: Int) {
		cursor.wrapPending = false
		cursor.x = min(max(cursor.x + dx, 0), cols - 1)
		// A cursor inside the scroll region stays inside it when moving vertically.
		let inside = cursor.y >= scrollTop && cursor.y <= scrollBottom
		cursor.y = min(max(cursor.y + dy, inside ? scrollTop : 0), inside ? scrollBottom : rows - 1)
	}

	var cursorRow: Int { cursor.originMode ? cursor.y - scrollTop : cursor.y }

	func setScrollRegion(top: Int, bottom: Int) {
		let t = max(top, 0), b = min(bottom, rows - 1)
		guard t < b else { return }
		scrollTop = t
		scrollBottom = b
		moveTo(row: 0, col: 0)
	}

	// MARK: Scrolling and erasing

	func scroll(up n: Int) {
		let n = min(n, scrollBottom - scrollTop + 1)
		guard n > 0 else { return }
		// Lines leaving the top are cleared and reused at the bottom, so scrolling allocates nothing.
		var blank = Cell()
		blank.bg = cursor.pen.bg
		for _ in 0..<n {
			var line = grid.remove(at: scrollTop)
			if scrollTop == 0, !isAlternate { scrollback.append(line) }
			for c in line.cells.indices { line.cells[c] = blank }
			line.wrapped = false
			grid.insert(line, at: scrollBottom)
		}
		if scrollTop == 0, !isAlternate { onScrollbackGrew?() }
		touchAll()
	}

	func scroll(down n: Int) {
		let n = min(n, scrollBottom - scrollTop + 1)
		guard n > 0 else { return }
		grid.removeSubrange(scrollBottom - n + 1...scrollBottom)
		grid.insert(contentsOf: (0..<n).map { _ in blankLine() }, at: scrollTop)
		touchAll()
	}

	func insertLines(_ n: Int) {
		guard cursor.y >= scrollTop, cursor.y <= scrollBottom else { return }
		let n = min(n, scrollBottom - cursor.y + 1)
		grid.removeSubrange(scrollBottom - n + 1...scrollBottom)
		grid.insert(contentsOf: (0..<n).map { _ in blankLine() }, at: cursor.y)
		carriageReturn()
		touchAll()
	}

	func deleteLines(_ n: Int) {
		guard cursor.y >= scrollTop, cursor.y <= scrollBottom else { return }
		let n = min(n, scrollBottom - cursor.y + 1)
		grid.removeSubrange(cursor.y..<cursor.y + n)
		grid.insert(contentsOf: (0..<n).map { _ in blankLine() }, at: scrollBottom - n + 1)
		carriageReturn()
		touchAll()
	}

	private func blank(_ row: Int, _ range: Range<Int>) {
		var cell = Cell()
		cell.bg = cursor.pen.bg
		for c in range { grid[row].cells[c] = cell }
		touch(row)
	}

	func insertChars(_ n: Int) {
		let n = min(n, cols - cursor.x)
		grid[cursor.y].cells.removeSubrange(cols - n..<cols)
		grid[cursor.y].cells.insert(contentsOf: Array(repeating: Cell(bg: cursor.pen.bg), count: n), at: cursor.x)
		touch(cursor.y)
	}

	func deleteChars(_ n: Int) {
		let n = min(n, cols - cursor.x)
		grid[cursor.y].cells.removeSubrange(cursor.x..<cursor.x + n)
		grid[cursor.y].cells += Array(repeating: Cell(bg: cursor.pen.bg), count: n)
		touch(cursor.y)
	}

	func eraseChars(_ n: Int) { blank(cursor.y, cursor.x..<min(cursor.x + n, cols)) }

	/// 0 from the cursor, 1 to the cursor, 2 the whole line.
	func eraseInLine(_ mode: Int) {
		switch mode {
		case 1: blank(cursor.y, 0..<cursor.x + 1)
		case 2: blank(cursor.y, 0..<cols)
		default: blank(cursor.y, cursor.x..<cols)
		}
		cursor.wrapPending = false
		grid[cursor.y].wrapped = false
	}

	/// 0 from the cursor, 1 to the cursor, 2 everything, 3 everything and the scrollback.
	func eraseInDisplay(_ mode: Int) {
		switch mode {
		case 0:
			eraseInLine(0)
			for r in cursor.y + 1..<rows { blank(r, 0..<cols); grid[r].wrapped = false }
		case 1:
			eraseInLine(1)
			for r in 0..<cursor.y { blank(r, 0..<cols); grid[r].wrapped = false }
		default:
			for r in 0..<rows { blank(r, 0..<cols); grid[r].wrapped = false }
			if mode == 3 { scrollback.removeAll(); onScrollbackGrew?() }
		}
		touchAll()
	}

	// MARK: State

	func saveCursor() { savedCursor = cursor }

	func restoreCursor() {
		cursor = savedCursor
		cursor.x = min(cursor.x, cols - 1)
		cursor.y = min(cursor.y, rows - 1)
	}

	/// Mode 1049 (and 47, 1047): the alternate screen has no scrollback.
	func setAlternate(_ on: Bool, saveCursor: Bool) {
		guard on != isAlternate else { return }
		isAlternate = on
		if on {
			if saveCursor { self.saveCursor() }
			mainGrid = grid
			grid = (0..<rows).map { _ in blankLine() }
		} else if let main = mainGrid {
			grid = main
			mainGrid = nil
			if saveCursor { restoreCursor() }
		}
		touchAll()
	}

	/// ESC c.
	func reset() {
		setAlternate(false, saveCursor: false)
		cursor = Cursor()
		savedCursor = Cursor()
		scrollTop = 0
		scrollBottom = rows - 1
		tabs = Self.defaultTabs(cols)
		autoWrap = true
		insertMode = false
		cursorKeysApplication = false
		cursorVisible = true
		bracketedPaste = false
		focusReporting = false
		mouse = .off
		sgrMouse = false
		cursorShape = 0
		cursorBlinks = true
		eraseInDisplay(2)
	}

	/// ESC # 8.
	func fillWithE() {
		for r in 0..<rows { for c in 0..<cols { grid[r].cells[c] = Cell(scalar: 69) } }
		touchAll()
	}

	func ring() { onBell?() }
}
