import AppKit

@MainActor
protocol TerminalViewDelegate: AnyObject {
	func terminal(_ view: TerminalView, titleChanged title: String)
	/// The program ended with this exit status, nil when a signal ended it or it did not start.
	func terminal(_ view: TerminalView, exited status: Int32?)
}

/// A terminal in the system's text colors, following light and dark mode. Programs in it cannot
/// use the clipboard (OSC 52) and links in their output open only when clicked with ⌘, and only
/// web and mail ones.
final class TerminalView: NSView {
	weak var delegate: TerminalViewDelegate?
	private let screen: TerminalScreen
	private var parser = TerminalParser()
	private var process: TerminalProcess?
	private(set) var hasEnded = false
	var shellPid: pid_t { process?.pid ?? 0 }
	var foregroundProgram: String? { process?.foregroundProgram }

	private let scroller = NSScroller(frame: NSRect(x: 0, y: 0, width: 15, height: 100))
	private var theme = Theme()
	private var fonts: [CTFont] = []
	private var glyphs: [[UInt32: CGGlyph]] = [[:], [:], [:], [:]]
	private var colorCache: [UInt32: CGColor] = [:]
	private var cell = CGSize(width: 8, height: 16)
	private var baseline: CGFloat = 12
	private let padX: CGFloat = 8
	private let padY: CGFloat = 2

	/// Lines the view is scrolled up into the scrollback.
	private var offset = 0
	private var knownScrollback = 0
	private var scrollRemainder: CGFloat = 0
	private var selection: (from: TerminalPosition, to: TerminalPosition)?
	private var anchor: TerminalPosition?
	private var dragged = false
	private var pressedButton: Int?
	private var lastReported = (col: -1, row: -1)
	private var marked: NSAttributedString?
	private var focused = false
	private var blinkOn = true
	private var blinkTimer: Timer?
	private var findBar: TerminalFindBar?
	private var matches: [(from: TerminalPosition, to: TerminalPosition)] = []
	private var matchLines: [Int: [ClosedRange<Int>]] = [:]
	private var currentMatch: Int?
	private var hover: (url: URL, line: Int, cols: ClosedRange<Int>)?

	var font: NSFont = .monospacedSystemFont(ofSize: 12, weight: .regular) {
		didSet {
			buildFonts()
			fit()
			needsDisplay = true
		}
	}

	override init(frame: NSRect) {
		screen = TerminalScreen(cols: 80, rows: 24)
		super.init(frame: frame)
		scroller.target = self
		scroller.action = #selector(scrollerMoved(_:))
		scroller.isHidden = true
		addSubview(scroller)
		screen.onTitle = { [unowned self] in delegate?.terminal(self, titleChanged: $0) }
		screen.onReply = { [unowned self] in process?.send($0) }
		screen.onBell = { NSSound.beep() }
		screen.onScrollbackGrew = { [unowned self] in scrollbackChanged() }
		clipsToBounds = true // the background must not cover what is around the terminal
		setAccessibilityElement(true)
		setAccessibilityRole(.textArea)
		setAccessibilityLabel(Strings.panel.terminal.label)
		buildFonts()
		applyColors()
		fit()
	}

	required init?(coder: NSCoder) { fatalError("not supported") }

	/// Links come from program output, which may show other text than the address.
	static func opens(_ url: URL) -> Bool {
		["http", "https", "mailto"].contains(url.scheme?.lowercased())
	}

	// MARK: Process

	func startProcess(executable: String, args: [String], environment: [String], execName: String?, currentDirectory: String?) {
		process = TerminalProcess(
			executable: executable, arguments: [execName ?? executable] + args, environment: environment,
			directory: currentDirectory, size: (screen.cols, screen.rows),
			onOutput: { [weak self] bytes in MainActor.assumeIsolated { self?.receive(bytes) } },
			onExit: { [weak self] status in MainActor.assumeIsolated { self?.finish(status) } })
		if process == nil { finish(nil) }
	}

	/// Hangs up the program. `exited` is still reported unless the delegate was removed.
	func terminate() { process?.hangUp() }

	private func finish(_ status: Int32?) {
		guard !hasEnded else { return }
		hasEnded = true
		process = nil
		delegate?.terminal(self, exited: status)
	}

	private func receive(_ bytes: [UInt8]) {
		let alternate = screen.isAlternate, cursorBefore = screen.cursor.y
		parser.feed(bytes, into: screen)
		if alternate != screen.isAlternate {
			selection = nil
			offset = 0
		}
		var (rows, all) = screen.takeDirty()
		// The cursor may have moved or changed without any text being written.
		let cursorRows = min(cursorBefore, screen.cursor.y)...max(cursorBefore, screen.cursor.y)
		rows = rows.map { min($0.lowerBound, cursorRows.lowerBound)...max($0.upperBound, cursorRows.upperBound) } ?? cursorRows
		if offset > 0 || all {
			needsDisplay = true
		} else if let rows {
			setNeedsDisplay(NSRect(x: 0, y: padY + CGFloat(rows.lowerBound) * cell.height, width: bounds.width,
			                       height: CGFloat(rows.count) * cell.height))
		}
		updateScroller()
	}

	private func scrollbackChanged() {
		let delta = screen.scrollbackCount - knownScrollback
		knownScrollback = screen.scrollbackCount
		if offset > 0 { offset = min(max(offset + delta, 0), screen.scrollbackCount) }
	}

	// MARK: Size and fonts

	private func buildFonts() {
		let manager = NSFontManager.shared
		let bold = manager.convert(font, toHaveTrait: .boldFontMask)
		let italic = manager.convert(font, toHaveTrait: .italicFontMask)
		let both = manager.convert(bold, toHaveTrait: .italicFontMask)
		fonts = [font, bold, italic, both].map { $0 as CTFont }
		glyphs = [[:], [:], [:], [:]]
		var m = [UniChar(0x4D)], g: [CGGlyph] = [0]
		CTFontGetGlyphsForCharacters(fonts[0], &m, &g, 1)
		var advance = CGSize.zero
		CTFontGetAdvancesForGlyphs(fonts[0], .horizontal, &g, &advance, 1)
		let ascent = CTFontGetAscent(fonts[0]), descent = CTFontGetDescent(fonts[0]), leading = CTFontGetLeading(fonts[0])
		cell = CGSize(width: max(advance.width, 1), height: ceil(ascent + descent + leading))
		baseline = ceil(ascent + leading / 2)
	}

	private var scrollerReserve: CGFloat {
		scroller.scrollerStyle == .legacy ? NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy) : 0
	}

	override var isFlipped: Bool { true }
	override var isOpaque: Bool { true }
	override var acceptsFirstResponder: Bool { true }

	override func layout() {
		super.layout()
		let width = NSScroller.scrollerWidth(for: .regular, scrollerStyle: scroller.scrollerStyle)
		scroller.frame = NSRect(x: bounds.width - width, y: 0, width: width, height: bounds.height)
		fit()
	}

	/// Resizes the terminal to the whole cells that fit. A panel folded to nothing keeps the size.
	private func fit() {
		let width = bounds.width - 2 * padX - scrollerReserve, height = bounds.height - 2 * padY
		guard width >= cell.width, height >= cell.height else { return }
		let cols = Int(width / cell.width), rows = Int(height / cell.height)
		guard cols != screen.cols || rows != screen.rows else { return }
		screen.resize(cols: cols, rows: rows)
		_ = screen.takeDirty()
		process?.resize(cols: cols, rows: rows)
		selection = nil
		scrollbackChanged()
		offset = min(offset, screen.scrollbackCount)
		updateScroller()
		needsDisplay = true
	}

	// MARK: Colors

	private struct Theme {
		var foreground = CGColor(gray: 0, alpha: 1)
		var background = CGColor(gray: 1, alpha: 1)
		var cursor = CGColor(gray: 0.5, alpha: 1)
		var selection = CGColor(gray: 0.8, alpha: 1)
		var match = CGColor(gray: 0.8, alpha: 1)
		var currentMatch = CGColor(gray: 0.6, alpha: 1)
		var link = CGColor(gray: 0.5, alpha: 1)
		var palette: [CGColor] = []
	}

	private static let dark: [Int] = [
		0x484848, 0xFF5F5F, 0x5FD787, 0xFFD75F, 0x5FAFFF, 0xD787FF, 0x5FD7D7, 0xE4E4E4,
		0x7C7C7C, 0xFF8787, 0x87FFAF, 0xFFFF87, 0x87AFFF, 0xFF87FF, 0x87FFFF, 0xFFFFFF,
	]
	private static let light: [Int] = [
		0x1C1C1C, 0xC7352F, 0x2F8F2F, 0x9A6E00, 0x2A5FC7, 0x9D3BB0, 0x1A8A8A, 0x6E6E6E,
		0x4A4A4A, 0xE5483F, 0x3CB043, 0xB8860B, 0x4682E0, 0xB455C9, 0x2AA5A5, 0x909090,
	]

	private static func color(_ hex: Int) -> CGColor {
		CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
		        blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
	}

	func applyColors() {
		let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
		var theme = Theme()
		effectiveAppearance.performAsCurrentDrawingAppearance {
			theme.foreground = NSColor.textColor.cgColor
			theme.background = NSColor.textBackgroundColor.cgColor
			theme.cursor = NSColor.controlAccentColor.cgColor
			theme.selection = NSColor.selectedTextBackgroundColor.cgColor
			theme.match = NSColor.systemYellow.withAlphaComponent(0.55).cgColor
			theme.currentMatch = NSColor.systemOrange.cgColor
			theme.link = NSColor.linkColor.cgColor
		}
		theme.palette = (isDark ? Self.dark : Self.light).map(Self.color)
		let levels = [0, 95, 135, 175, 215, 255]
		for i in 16..<232 { theme.palette.append(Self.color(levels[(i - 16) / 36] << 16 | levels[(i - 16) / 6 % 6] << 8 | levels[(i - 16) % 6])) }
		for i in 0..<24 { let v = 8 + 10 * i; theme.palette.append(Self.color(v << 16 | v << 8 | v)) }
		self.theme = theme
		colorCache = [:]
		needsDisplay = true
	}

	override func viewDidChangeEffectiveAppearance() {
		super.viewDidChangeEffectiveAppearance()
		applyColors()
	}

	private func resolve(_ color: TerminalColor, default fallback: CGColor) -> CGColor {
		if let i = color.paletteIndex { return theme.palette[i] }
		guard let c = color.components else { return fallback }
		if let cached = colorCache[color.raw] { return cached }
		if colorCache.count > 1024 { colorCache = [:] }
		let made = CGColor(srgbRed: CGFloat(c.r) / 255, green: CGFloat(c.g) / 255, blue: CGFloat(c.b) / 255, alpha: 1)
		colorCache[color.raw] = made
		return made
	}

	// MARK: Drawing

	private var topLine: Int { screen.scrollbackCount - offset }

	private func glyph(_ scalar: UInt32, style: Int) -> CGGlyph {
		if let cached = glyphs[style][scalar] { return cached }
		var chars = Array(String(TerminalScreen.scalar(scalar)).utf16)
		var found = [CGGlyph](repeating: 0, count: chars.count)
		let ok = CTFontGetGlyphsForCharacters(fonts[style], &chars, &found, chars.count)
		let result = ok ? found[0] : 0
		glyphs[style][scalar] = result
		return result
	}

	override func draw(_ dirtyRect: NSRect) {
		guard let context = NSGraphicsContext.current?.cgContext else { return }
		EditorView.smoothFonts(context) // accents stay visible on displays without Retina
		context.setFillColor(theme.background)
		context.fill(dirtyRect)
		let first = max(Int((dirtyRect.minY - padY) / cell.height), 0)
		let last = min(Int((dirtyRect.maxY - padY) / cell.height), screen.rows - 1)
		guard first <= last else { return }
		let blinkHidden = focused && screen.cursorBlinks && !blinkOn
		let cursorLine = offset == 0 && screen.cursorVisible && !blinkHidden ? screen.scrollbackCount + screen.cursor.y : -1
		for row in first...last { drawRow(row, line: topLine + row, cursorLine: cursorLine, in: context) }
		if let marked, cursorLine >= 0 { drawMarked(marked) }
	}

	private func drawRow(_ row: Int, line index: Int, cursorLine: Int, in context: CGContext) {
		let line = screen.line(at: index)
		let y = padY + CGFloat(row) * cell.height
		let selected = selectedColumns(line: index)
		let absolute = screen.position(line: index, col: 0).line
		let matchRanges = matchLines[absolute] ?? []
		let current = currentMatch.flatMap { matches[$0].from.line == absolute ? matches[$0] : nil }
		let blockCursor = index == cursorLine && focused && screen.cursorShape == 0
		let cursorColumn = index == cursorLine ? screen.cursor.x : -1
		let count = min(line.cells.count, screen.cols)
		// Runs of cells with the same look.
		var runs: [(start: Int, end: Int)] = []
		func special(_ c: Int) -> Int {
			if c == cursorColumn && blockCursor { return 2 }
			if selected?.contains(c) == true { return 1 }
			if let current, c >= current.from.col, c <= current.to.col { return 4 }
			return matchRanges.contains { $0.contains(c) } ? 3 : 0
		}
		func same(_ a: Int, _ b: Int) -> Bool {
			let x = line.cells[a], z = line.cells[b]
			return x.fg == z.fg && x.bg == z.bg && x.flags.subtracting(.wide) == z.flags.subtracting(.wide) && special(a) == special(b)
		}
		var start = 0
		while start < count {
			var end = start + 1
			while end < count, same(start, end) { end += 1 }
			runs.append((start, end))
			start = end
		}
		// The cursor and selection past the last cell of the line.
		var tail: [(Int, Int)] = []
		if blockCursor, cursorColumn >= count { tail.append((cursorColumn, 2)) }
		if let selected, selected.upperBound >= count { tail.append((max(selected.lowerBound, count), 1)) }

		func look(_ cell: Cell, _ special: Int) -> (fg: CGColor, bg: CGColor, fill: Bool) {
			var fg = resolve(cell.fg, default: theme.foreground), bg = resolve(cell.bg, default: theme.background)
			var fill = !cell.bg.isDefault
			if cell.flags.contains(.inverse) {
				swap(&fg, &bg)
				fill = true
			}
			if special == 1 { (bg, fill) = (theme.selection, true) }
			if special == 2 { (fg, bg, fill) = (theme.background, theme.cursor, true) }
			if special >= 3 { (fg, bg, fill) = (CGColor(gray: 0, alpha: 1), special == 4 ? theme.currentMatch : theme.match, true) }
			if cell.flags.contains(.dim) { fg = fg.copy(alpha: 0.6) ?? fg }
			return (fg, bg, fill)
		}

		for run in runs {
			let c = line.cells[run.start]
			let l = look(c, special(run.start))
			guard l.fill else { continue }
			context.setFillColor(l.bg)
			context.fill(CGRect(x: padX + CGFloat(run.start) * cell.width, y: y,
			                    width: CGFloat(run.end - run.start) * cell.width, height: cell.height))
		}
		for (column, kind) in tail {
			let width = kind == 2 ? 1 : screen.cols - column
			context.setFillColor(kind == 2 ? theme.cursor : theme.selection)
			context.fill(CGRect(x: padX + CGFloat(column) * cell.width, y: y, width: CGFloat(width) * cell.width, height: cell.height))
		}

		var positions: [CGPoint] = [], found: [CGGlyph] = []
		var fallback: [(column: Int, scalar: UInt32)] = []
		for run in runs {
			let c = line.cells[run.start]
			let l = look(c, special(run.start))
			context.setFillColor(l.fg)
			if !c.flags.contains(.hidden) {
				let style = (c.flags.contains(.bold) ? 1 : 0) + (c.flags.contains(.italic) ? 2 : 0)
				positions.removeAll(keepingCapacity: true)
				found.removeAll(keepingCapacity: true)
				for col in run.start..<run.end where line.cells[col].scalar > 32 {
					let g = glyph(line.cells[col].scalar, style: style)
					if g == 0 { fallback.append((col, line.cells[col].scalar)); continue }
					found.append(g)
					positions.append(CGPoint(x: padX + CGFloat(col) * cell.width, y: -(y + baseline)))
				}
				if !found.isEmpty {
					// The view is flipped, glyphs are drawn upright in a flipped copy of it.
					context.saveGState()
					context.scaleBy(x: 1, y: -1)
					context.textMatrix = .identity // drawing text elsewhere moves the text position
					CTFontDrawGlyphs(fonts[style], found, positions, found.count, context)
					context.restoreGState()
				}
				for (col, scalar) in fallback {
					NSAttributedString(string: String(TerminalScreen.scalar(scalar)), attributes: [
						.font: font, .foregroundColor: NSColor(cgColor: l.fg) ?? .textColor,
					]).draw(at: NSPoint(x: padX + CGFloat(col) * cell.width, y: y + baseline - CTFontGetAscent(fonts[0])))
				}
				fallback.removeAll(keepingCapacity: true)
			}
			let width = CGFloat(run.end - run.start) * cell.width, x = padX + CGFloat(run.start) * cell.width
			if c.flags.contains(.underline) { context.fill(CGRect(x: x, y: y + baseline + 1.5, width: width, height: 1)) }
			if c.flags.contains(.strike) { context.fill(CGRect(x: x, y: y + cell.height / 2, width: width, height: 1)) }
		}

		if let hover, hover.line == absolute {
			context.setFillColor(theme.link)
			context.fill(CGRect(x: padX + CGFloat(hover.cols.lowerBound) * cell.width, y: y + baseline + 1.5,
			                    width: CGFloat(hover.cols.count) * cell.width, height: 1))
		}
		guard index == cursorLine, !blockCursor || screen.cursorShape != 0 else { return }
		context.setFillColor(theme.cursor)
		context.setStrokeColor(theme.cursor)
		let box = CGRect(x: padX + CGFloat(cursorColumn) * cell.width, y: y, width: cell.width, height: cell.height)
		switch (focused, screen.cursorShape) {
		case (false, _): context.stroke(box.insetBy(dx: 0.5, dy: 0.5))
		case (_, 1): context.fill(CGRect(x: box.minX, y: box.maxY - 2, width: box.width, height: 2))
		default: context.fill(CGRect(x: box.minX, y: box.minY, width: 2, height: box.height))
		}
	}

	private func drawMarked(_ text: NSAttributedString) {
		let origin = NSPoint(x: padX + CGFloat(screen.cursor.x) * cell.width, y: padY + CGFloat(screen.cursor.y) * cell.height)
		let attributes: [NSAttributedString.Key: Any] = [
			.font: font, .foregroundColor: NSColor.textColor, .backgroundColor: NSColor.textBackgroundColor,
			.underlineStyle: NSUnderlineStyle.single.rawValue,
		]
		NSAttributedString(string: text.string, attributes: attributes).draw(at: origin)
	}

	/// The columns of a line (as the view shows it) inside the selection.
	private func selectedColumns(line index: Int) -> ClosedRange<Int>? {
		guard let selection else { return nil }
		let (a, b) = selection.from <= selection.to ? (selection.from, selection.to) : (selection.to, selection.from)
		let line = screen.position(line: index, col: 0).line
		guard line >= a.line, line <= b.line else { return nil }
		return (line == a.line ? a.col : 0)...(line == b.line ? b.col : screen.cols - 1)
	}

	// MARK: Scrolling

	@objc private func scrollerMoved(_ sender: NSScroller) {
		let maxOffset = screen.scrollbackCount
		switch sender.hitPart {
		case .decrementPage: scroll(by: screen.rows - 1)
		case .incrementPage: scroll(by: -(screen.rows - 1))
		default: setOffset(Int((1 - sender.doubleValue) * Double(maxOffset)))
		}
	}

	private func setOffset(_ value: Int) {
		let clamped = screen.isAlternate ? 0 : min(max(value, 0), screen.scrollbackCount)
		guard clamped != offset else { return }
		offset = clamped
		needsDisplay = true
		updateScroller()
	}

	/// Positive scrolls up into the older lines.
	private func scroll(by lines: Int) { setOffset(offset + lines) }

	private func updateScroller() {
		let maxOffset = screen.scrollbackCount
		knownScrollback = maxOffset
		scroller.isHidden = maxOffset == 0 || screen.isAlternate
		guard !scroller.isHidden else { return }
		scroller.knobProportion = CGFloat(screen.rows) / CGFloat(screen.lineCount)
		scroller.doubleValue = 1 - Double(offset) / Double(maxOffset)
	}

	override func scrollWheel(with event: NSEvent) {
		let precise = event.hasPreciseScrollingDeltas
		scrollRemainder += precise ? event.scrollingDeltaY / cell.height : event.scrollingDeltaY
		let lines = Int(scrollRemainder)
		guard lines != 0 else { return }
		scrollRemainder -= CGFloat(lines)
		if reports(event) {
			for _ in 0..<min(abs(lines), 10) { report(button: lines > 0 ? 64 : 65, event: event, press: true) }
		} else if screen.isAlternate {
			let key = lines > 0 ? "A" : "B"
			let move = "\u{1B}" + (screen.cursorKeysApplication ? "O" : "[") + key
			send(String(repeating: move, count: min(abs(lines), 10)))
		} else {
			scroll(by: lines)
		}
	}

	// MARK: Keyboard

	private func send(_ text: String) { process?.send(Array(text.utf8)) }

	private func typed() {
		restartBlink()
		selection = nil
		if offset != 0 { setOffset(0) }
		needsDisplay = true
	}

	/// Control with a letter belongs to the shell (⌃R searches its history, ⌃D ends its input), not to
	/// a menu command with the same keys, which would be asked next.
	override func performKeyEquivalent(with event: NSEvent) -> Bool {
		guard window?.firstResponder === self, event.type == .keyDown,
		      event.modifierFlags.intersection([.shift, .control, .option, .command]) == .control,
		      let key = event.charactersIgnoringModifiers?.lowercased().unicodeScalars.first, ("a"..."z").contains(key)
		else { return super.performKeyEquivalent(with: event) }
		keyDown(with: event)
		return true
	}

	override func keyDown(with event: NSEvent) {
		if hasMarkedText() { return interpretKeyEvents([event]) }
		let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
		if flags.contains(.command) { return }
		if flags == .shift, event.keyCode == 116 || event.keyCode == 121 {
			return scroll(by: event.keyCode == 116 ? screen.rows - 1 : -(screen.rows - 1))
		}
		if let sequence = sequence(for: event, flags) {
			typed()
			return send(sequence)
		}
		interpretKeyEvents([event])
	}

	/// What the special keys and Control combinations send, nil for keys that type text.
	private func sequence(for event: NSEvent, _ flags: NSEvent.ModifierFlags) -> String? {
		let esc = "\u{1B}"
		let modifier = 1 + (flags.contains(.shift) ? 1 : 0) + (flags.contains(.option) ? 2 : 0) + (flags.contains(.control) ? 4 : 0)
		func csi(_ final: String, _ number: Int = 1) -> String {
			modifier == 1 ? (number == 1 ? esc + "[" + final : "\(esc)[\(number)\(final)") : "\(esc)[\(number);\(modifier)\(final)"
		}
		func cursorKey(_ final: String) -> String {
			modifier == 1 ? esc + (screen.cursorKeysApplication ? "O" : "[") + final : csi(final)
		}
		switch event.keyCode {
		case 36, 76: return "\r"
		case 48: return flags.contains(.shift) ? esc + "[Z" : "\t"
		case 51: return flags.contains(.option) ? esc + "\u{7F}" : "\u{7F}"
		case 53: return esc
		case 126: return cursorKey("A")
		case 125: return cursorKey("B")
		case 124: return flags == .option ? esc + "f" : cursorKey("C")
		case 123: return flags == .option ? esc + "b" : cursorKey("D")
		case 115: return cursorKey("H")
		case 119: return cursorKey("F")
		case 114: return csi("~", 2)
		case 117: return csi("~", 3)
		case 116: return csi("~", 5)
		case 121: return csi("~", 6)
		case 122: return modifier == 1 ? esc + "OP" : csi("P")
		case 120: return modifier == 1 ? esc + "OQ" : csi("Q")
		case 99: return modifier == 1 ? esc + "OR" : csi("R")
		case 118: return modifier == 1 ? esc + "OS" : csi("S")
		case 96: return csi("~", 15)
		case 97: return csi("~", 17)
		case 98: return csi("~", 18)
		case 100: return csi("~", 19)
		case 101: return csi("~", 20)
		case 109: return csi("~", 21)
		case 103: return csi("~", 23)
		case 111: return csi("~", 24)
		default: break
		}
		guard flags.contains(.control), let key = event.charactersIgnoringModifiers?.unicodeScalars.first?.value else { return nil }
		let code: UInt32? = switch key {
		case 0x41...0x5A, 0x61...0x7A: key & 0x1F
		case 0x40, 0x20, 0x32: 0
		case 0x5B, 0x33: 0x1B
		case 0x5C, 0x34: 0x1C
		case 0x5D, 0x35: 0x1D
		case 0x5E, 0x36: 0x1E
		case 0x5F, 0x2D, 0x37: 0x1F
		case 0x3F, 0x38: 0x7F
		default: nil
		}
		return code.map { String(TerminalScreen.scalar($0)) }
	}

	/// The cursor blinks while the terminal has the focus, unless the user reduces motion. Typing shows it at once.
	private func restartBlink() {
		blinkTimer?.invalidate()
		blinkTimer = nil
		setBlink(true)
		guard focused, screen.cursorBlinks, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
		blinkTimer = Timer.scheduledTimer(withTimeInterval: 0.55, repeats: true) { [weak self] _ in
			MainActor.assumeIsolated {
				guard let self, self.focused, self.window != nil else { return self?.restartBlink() ?? () }
				self.setBlink(!self.blinkOn)
			}
		}
	}

	private func setBlink(_ on: Bool) {
		guard on != blinkOn else { return }
		blinkOn = on
		setNeedsDisplay(NSRect(x: 0, y: padY + CGFloat(screen.cursor.y) * cell.height, width: bounds.width, height: cell.height))
	}

	override func becomeFirstResponder() -> Bool {
		focused = true
		restartBlink()
		needsDisplay = true
		if screen.focusReporting { send("\u{1B}[I") }
		return super.becomeFirstResponder()
	}

	override func resignFirstResponder() -> Bool {
		focused = false
		restartBlink()
		needsDisplay = true
		if screen.focusReporting { send("\u{1B}[O") }
		return super.resignFirstResponder()
	}

	// MARK: Clipboard

	@objc func copy(_ sender: Any?) {
		guard let text = selectedText, !text.isEmpty else { return }
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(text, forType: .string)
	}

	@objc func paste(_ sender: Any?) {
		guard let text = NSPasteboard.general.string(forType: .string) else { return }
		// Control characters (an Escape could end the bracket and run what follows) do not get through.
		var clean = String.UnicodeScalarView()
		let normalized = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
		clean.append(contentsOf: normalized.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F || $0 == "\r" || $0 == "\t" })
		typed()
		send(screen.bracketedPaste ? "\u{1B}[200~" + String(clean) + "\u{1B}[201~" : String(clean))
	}

	override func selectAll(_ sender: Any?) {
		selection = (screen.position(line: 0, col: 0), screen.position(line: screen.lineCount - 1, col: screen.cols - 1))
		needsDisplay = true
	}

	private var selectedText: String? {
		selection.map { screen.text(from: $0.from, to: $0.to) }
	}

	// MARK: Mouse

	private func cell(at event: NSEvent) -> (col: Int, row: Int) {
		let p = convert(event.locationInWindow, from: nil)
		return (min(max(Int((p.x - padX) / cell.width), 0), screen.cols - 1), min(max(Int((p.y - padY) / cell.height), 0), screen.rows - 1))
	}

	private func position(of event: NSEvent) -> TerminalPosition {
		let c = cell(at: event)
		return screen.position(line: topLine + c.row, col: c.col)
	}

	/// Shift selects and ⌘ opens links even while a program has the mouse.
	private func reports(_ event: NSEvent) -> Bool { screen.mouse != .off && event.modifierFlags.isDisjoint(with: [.shift, .command]) }

	private func report(button: Int, event: NSEvent, press: Bool, motion: Bool = false) {
		let c = cell(at: event)
		var code = button
		if event.modifierFlags.contains(.shift) { code += 4 }
		if event.modifierFlags.contains(.option) { code += 8 }
		if event.modifierFlags.contains(.control) { code += 16 }
		if motion { code += 32 }
		if screen.sgrMouse {
			send("\u{1B}[<\(code);\(c.col + 1);\(c.row + 1)\(press ? "M" : "m")")
		} else if c.col < 223, c.row < 223 {
			let bytes: [UInt8] = [0x1B, 0x5B, 0x4D, UInt8((press ? code : 3) + 32), UInt8(c.col + 33), UInt8(c.row + 33)]
			process?.send(bytes)
		}
	}

	override func mouseDown(with event: NSEvent) {
		window?.makeFirstResponder(self)
		dragged = false
		if reports(event) { return pressMouse(0, event) }
		let p = position(of: event)
		anchor = p
		switch event.clickCount {
		case 1:
			if event.modifierFlags.contains(.shift), let selection { // extends the selection
				anchor = selection.from
				self.selection = (selection.from, p)
			} else {
				selection = nil
			}
		case 2: selection = word(at: p)
		default: selection = (TerminalPosition(line: p.line, col: 0), TerminalPosition(line: p.line, col: screen.cols - 1))
		}
		needsDisplay = true
	}

	private func pressMouse(_ button: Int, _ event: NSEvent) {
		pressedButton = button
		lastReported = cell(at: event)
		report(button: button, event: event, press: true)
	}

	override func mouseDragged(with event: NSEvent) {
		if let button = pressedButton {
			let c = cell(at: event)
			guard screen.mouse == .drag, c != lastReported else { return }
			lastReported = c
			return report(button: button, event: event, press: true, motion: true)
		}
		guard let anchor, event.clickCount == 1 else { return }
		let point = convert(event.locationInWindow, from: nil)
		if point.y < 0 { scroll(by: 1) } else if point.y > bounds.height { scroll(by: -1) }
		dragged = true
		selection = (anchor, position(of: event))
		needsDisplay = true
	}

	override func mouseUp(with event: NSEvent) {
		if pressedButton != nil { return releaseMouse(event) }
		if !dragged, event.modifierFlags.contains(.command), let found = linkRange(at: position(of: event)) {
			NSWorkspace.shared.open(found.url)
		}
		anchor = nil
	}

	private func releaseMouse(_ event: NSEvent) {
		guard let button = pressedButton else { return }
		pressedButton = nil
		report(button: button, event: event, press: false)
	}

	override func rightMouseDown(with event: NSEvent) {
		if reports(event) { pressMouse(2, event) } else { super.rightMouseDown(with: event) }
	}

	override func rightMouseUp(with event: NSEvent) { releaseMouse(event) }

	override func otherMouseDown(with event: NSEvent) {
		if reports(event) { pressMouse(1, event) }
	}

	override func otherMouseUp(with event: NSEvent) { releaseMouse(event) }

	override func rightMouseDragged(with event: NSEvent) { mouseDragged(with: event) }
	override func otherMouseDragged(with event: NSEvent) { mouseDragged(with: event) }

	override func resetCursorRects() { addCursorRect(bounds, cursor: .iBeam) }

	private static let separators = Set(" \t\"'`()[]{}<>|,;".unicodeScalars.map(\.value))

	private func word(at p: TerminalPosition) -> (TerminalPosition, TerminalPosition) {
		let index = screen.index(of: p)
		guard index >= 0, index < screen.lineCount else { return (p, p) }
		let cells = screen.line(at: index).cells
		func isWord(_ c: Int) -> Bool { c < cells.count && cells[c].scalar != 0 && !Self.separators.contains(cells[c].scalar) }
		guard isWord(p.col) else { return (p, p) }
		var a = p.col, b = p.col
		while a > 0, isWord(a - 1) { a -= 1 }
		while b < screen.cols - 1, isWord(b + 1) { b += 1 }
		return (TerminalPosition(line: p.line, col: a), TerminalPosition(line: p.line, col: b))
	}

	private static let linkPattern = try? NSRegularExpression(pattern: #"(?:https?://|mailto:)[^\s<>"'`]+"#)

	/// The web or mail address at a position in the text and the columns it covers.
	private func linkRange(at p: TerminalPosition) -> (url: URL, line: Int, cols: ClosedRange<Int>)? {
		let index = screen.index(of: p)
		guard index >= 0, index < screen.lineCount else { return nil }
		let (text, columns) = screen.rowText(index)
		guard let offset = columns.lastIndex(where: { $0 <= p.col }) else { return nil }
		let ns = text as NSString
		for match in Self.linkPattern?.matches(in: text, range: NSRange(location: 0, length: ns.length)) ?? []
		where NSLocationInRange(offset, match.range) {
			var address = ns.substring(with: match.range)
			while let last = address.last, ".,;:!?)]}".contains(last) { address.removeLast() }
			let length = address.utf16.count
			guard let url = URL(string: address), Self.opens(url), offset < match.range.location + length else { return nil }
			let cols = columns[match.range.location]...columns[match.range.location + length - 1]
			// Hidden text (SGR 8) must not make the address differ from what is shown.
			let cells = screen.line(at: index).cells
			guard !cols.contains(where: { $0 < cells.count && cells[$0].flags.contains(.hidden) }) else { return nil }
			return (url, p.line, cols)
		}
		return nil
	}

	/// With ⌘ held, the link under the pointer is underlined and the pointer is a hand.
	private func updateHover(flags: NSEvent.ModifierFlags, at point: NSPoint) {
		var found: (url: URL, line: Int, cols: ClosedRange<Int>)?
		if flags.contains(.command), pressedButton == nil, bounds.contains(point) {
			let col = min(max(Int((point.x - padX) / cell.width), 0), screen.cols - 1)
			let row = min(max(Int((point.y - padY) / cell.height), 0), screen.rows - 1)
			found = linkRange(at: screen.position(line: topLine + row, col: col))
		}
		(found == nil ? NSCursor.iBeam : NSCursor.pointingHand).set()
		guard found?.url != hover?.url || found?.cols != hover?.cols || found?.line != hover?.line else { return }
		hover = found
		needsDisplay = true
	}

	override func updateTrackingAreas() {
		super.updateTrackingAreas()
		for area in trackingAreas { removeTrackingArea(area) }
		addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
		                               owner: self))
	}

	override func mouseMoved(with event: NSEvent) {
		updateHover(flags: event.modifierFlags, at: convert(event.locationInWindow, from: nil))
	}

	override func mouseExited(with event: NSEvent) { updateHover(flags: [], at: .zero) }

	override func flagsChanged(with event: NSEvent) {
		if let window { updateHover(flags: event.modifierFlags, at: convert(window.mouseLocationOutsideOfEventStream, from: nil)) }
		super.flagsChanged(with: event)
	}

	// MARK: Find

	/// ⌘F: the find bar over the terminal.
	func showFind() {
		let bar = findBar ?? makeFindBar()
		if bar.field.stringValue.isEmpty, let text = selectedText, !text.isEmpty, !text.contains("\n") {
			bar.field.stringValue = text
		} else if bar.field.stringValue.isEmpty, let text = FindPasteboard.read() {
			bar.field.stringValue = text
		}
		search(bar.field.stringValue)
		window?.makeFirstResponder(bar.field)
		bar.field.currentEditor()?.selectAll(nil)
	}

	private func makeFindBar() -> TerminalFindBar {
		let bar = TerminalFindBar()
		bar.translatesAutoresizingMaskIntoConstraints = false
		addSubview(bar)
		NSLayoutConstraint.activate([
			bar.topAnchor.constraint(equalTo: topAnchor, constant: 8),
			bar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -(8 + scrollerReserve + 8)),
			bar.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 8),
		])
		bar.onQuery = { [unowned self] in search($0) }
		bar.onStep = { [unowned self] in step(forward: $0) }
		bar.onClose = { [unowned self] in closeFind() }
		findBar = bar
		return bar
	}

	func closeFind() {
		if let text = findBar?.field.stringValue { FindPasteboard.write(text) }
		findBar?.removeFromSuperview()
		findBar = nil
		matches = []
		matchLines = [:]
		currentMatch = nil
		needsDisplay = true
		window?.makeFirstResponder(self)
	}

	/// Runs the search again (the output changed) and goes to the match nearest the end.
	private func search(_ query: String) {
		matches = screen.find(query)
		matchLines = [:]
		for m in matches { matchLines[m.from.line, default: []].append(m.from.col...m.to.col) }
		currentMatch = matches.indices.last
		reveal(currentMatch)
		showMatchStatus(query)
	}

	/// ⌘G and ⌘⇧G.
	func step(forward: Bool) {
		guard let bar = findBar else { return showFind() }
		let query = bar.field.stringValue
		if matches.isEmpty || screen.find(query).count != matches.count { search(query) }
		guard !matches.isEmpty else { return showMatchStatus(query) }
		let next = (currentMatch ?? (forward ? -1 : 0)) + (forward ? 1 : -1)
		currentMatch = (next + matches.count) % matches.count
		reveal(currentMatch)
		showMatchStatus(query)
	}

	private func showMatchStatus(_ query: String) {
		findBar?.show(count: matches.count, current: currentMatch, hasQuery: !query.isEmpty)
	}

	/// Scrolls so that the match is in view.
	private func reveal(_ match: Int?) {
		needsDisplay = true
		guard let match else { return }
		let index = screen.index(of: matches[match].from)
		if index < topLine || index >= topLine + screen.rows { setOffset(screen.scrollbackCount - max(index - screen.rows / 2, 0)) }
	}

	// MARK: Accessibility

	override func accessibilityValue() -> Any? {
		screen.text(from: screen.position(line: topLine, col: 0), to: screen.position(line: topLine + screen.rows - 1, col: screen.cols - 1))
	}
}

// MARK: - Text input (dead keys, input methods)

extension TerminalView: NSTextInputClient {
	func insertText(_ string: Any, replacementRange: NSRange) {
		marked = nil
		let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
		typed()
		send(text)
	}

	func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
		let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
		marked = text.isEmpty ? nil : NSAttributedString(string: text)
		needsDisplay = true
	}

	func unmarkText() {
		marked = nil
		needsDisplay = true
	}

	func hasMarkedText() -> Bool { marked != nil }
	func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }
	func markedRange() -> NSRange { marked.map { NSRange(location: 0, length: $0.length) } ?? NSRange(location: NSNotFound, length: 0) }
	func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? { nil }
	func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
	func characterIndex(for point: NSPoint) -> Int { 0 }
	override func doCommand(by selector: Selector) {}

	func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
		let local = NSRect(x: padX + CGFloat(screen.cursor.x) * cell.width, y: padY + CGFloat(screen.cursor.y) * cell.height,
		                   width: cell.width, height: cell.height)
		return window?.convertToScreen(convert(local, to: nil)) ?? local
	}
}

extension TerminalView: NSMenuItemValidation {
	func validateMenuItem(_ item: NSMenuItem) -> Bool {
		item.action == #selector(copy(_:)) ? selection != nil : true
	}
}
