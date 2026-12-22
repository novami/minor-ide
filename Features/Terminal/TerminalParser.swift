import Foundation

/// Reads the bytes a program writes (UTF-8 with xterm escape sequences) and applies them to a
/// `TerminalScreen`. Only what programs in a shell need is understood: cursor movement,
/// erasing, scrolling, colors, the alternate screen, mouse and paste modes, title and answers
/// to the usual queries. Everything else, including clipboard (OSC 52), links (OSC 8) and
/// graphics, is skipped without effect.
struct TerminalParser {
	private enum State { case ground, escape, intermediate, csi, osc, skipString }

	private var state = State.ground
	private var utf8Left = 0
	private var utf8Value: UInt32 = 0
	/// The smallest character that needs as many bytes as the one being read.
	private var utf8Least: UInt32 = 0
	private var params: [Int] = []
	private var colon: [Bool] = []
	private var current: Int?
	private var nextIsColon = false
	private var marker: UInt8 = 0
	private var intermediates: [UInt8] = []
	private var string: [UInt8] = []

	private static let maxParams = 32
	/// Real sequences have one or two, endless output must not grow the buffer.
	private static let maxIntermediates = 4

	private mutating func addIntermediate(_ b: UInt8) {
		if intermediates.count < Self.maxIntermediates { intermediates.append(b) }
	}
	private static let maxString = 4096

	mutating func feed(_ bytes: [UInt8], into screen: TerminalScreen) {
		bytes.withUnsafeBufferPointer { buffer in
			var i = 0
			while i < buffer.count {
				// A run of printable ASCII goes to the screen in one piece.
				if state == .ground, utf8Left == 0, buffer[i] >= 0x20, buffer[i] < 0x7F {
					var end = i + 1
					while end < buffer.count, buffer[end] >= 0x20, buffer[end] < 0x7F { end += 1 }
					screen.printASCII(UnsafeBufferPointer(rebasing: buffer[i..<end]))
					i = end
				} else {
					step(buffer[i], screen)
					i += 1
				}
			}
		}
	}

	private mutating func step(_ b: UInt8, _ screen: TerminalScreen) {
		switch state {
		case .ground: ground(b, screen)
		case .escape: escape(b, screen)
		case .intermediate:
			if b < 0x20 { control(b, screen) } else if b < 0x30 { addIntermediate(b) } else {
				dispatchEscape(b, screen)
				state = .ground
			}
		case .csi: csi(b, screen)
		case .osc:
			if b == 0x07 {
				endString(screen)
				state = .ground
			} else if b == 0x1B {
				endString(screen)
				state = .escape
			} else if string.count < Self.maxString { string.append(b) }
		case .skipString:
			if b == 0x1B { state = .escape }
		}
	}

	// MARK: Text and controls

	private mutating func ground(_ b: UInt8, _ screen: TerminalScreen) {
		if utf8Left > 0 {
			if b & 0xC0 == 0x80 {
				utf8Value = utf8Value << 6 | UInt32(b & 0x3F)
				utf8Left -= 1
				if utf8Left == 0 {
					// Written longer than needed it may hide a control character in the text to copy.
					let valid = utf8Value >= utf8Least && Unicode.Scalar(utf8Value) != nil
					screen.put(valid ? utf8Value : 0xFFFD)
				}
				return
			}
			utf8Left = 0
			screen.put(0xFFFD)
		}
		switch b {
		case 0x20...0x7E: screen.put(UInt32(b))
		case 0xC2...0xDF: (utf8Left, utf8Value, utf8Least) = (1, UInt32(b & 0x1F), 0x80)
		case 0xE0...0xEF: (utf8Left, utf8Value, utf8Least) = (2, UInt32(b & 0x0F), 0x800)
		case 0xF0...0xF4: (utf8Left, utf8Value, utf8Least) = (3, UInt32(b & 0x07), 0x10000)
		case 0x80...0xFF: screen.put(0xFFFD)
		default: control(b, screen)
		}
	}

	private mutating func control(_ b: UInt8, _ screen: TerminalScreen) {
		switch b {
		case 0x07: screen.ring()
		case 0x08: screen.backspace()
		case 0x09: screen.tab()
		case 0x0A, 0x0B, 0x0C: screen.lineFeed()
		case 0x0D: screen.carriageReturn()
		case 0x0E: screen.cursor.shifted = true
		case 0x0F: screen.cursor.shifted = false
		case 0x1B:
			state = .escape
			intermediates = []
		case 0x18, 0x1A: state = .ground
		default: break
		}
	}

	// MARK: Escape sequences

	private mutating func escape(_ b: UInt8, _ screen: TerminalScreen) {
		switch b {
		case 0x5B:
			state = .csi
			params = []
			colon = []
			current = nil
			nextIsColon = false
			marker = 0
			intermediates = []
		case 0x5D:
			state = .osc
			string = []
		case 0x50, 0x58, 0x5E, 0x5F: state = .skipString // DCS, SOS, PM, APC
		case 0x20...0x2F:
			state = .intermediate
			intermediates = [b]
		case 0x30...0x7E:
			dispatchEscape(b, screen)
			state = .ground
		default: control(b, screen)
		}
	}

	private func dispatchEscape(_ b: UInt8, _ screen: TerminalScreen) {
		if let first = intermediates.first {
			switch (first, b) {
			case (0x28, _): screen.cursor.g0Graphics = b == 0x30 // ESC ( 0
			case (0x29, _): screen.cursor.g1Graphics = b == 0x30
			case (0x23, 0x38): screen.fillWithE()
			default: break
			}
			return
		}
		switch b {
		case 0x37: screen.saveCursor() // 7
		case 0x38: screen.restoreCursor() // 8
		case 0x44: screen.lineFeed() // D
		case 0x45: screen.carriageReturn(); screen.lineFeed() // E
		case 0x48: screen.setTab() // H
		case 0x4D: screen.reverseIndex() // M
		case 0x63: screen.reset() // c
		default: break // = > \ and the rest
		}
	}

	// MARK: CSI

	private mutating func csi(_ b: UInt8, _ screen: TerminalScreen) {
		switch b {
		case 0x30...0x39:
			current = min((current ?? 0) * 10 + Int(b - 0x30), 65535)
		case 0x3A, 0x3B:
			pushParam()
			nextIsColon = b == 0x3A
		case 0x3C...0x3F: if params.isEmpty, current == nil { marker = b }
		case 0x20...0x2F: addIntermediate(b)
		case 0x40...0x7E:
			if current != nil || !params.isEmpty { pushParam() }
			dispatchCSI(b, screen)
			state = .ground
		default: control(b, screen)
		}
	}

	private mutating func pushParam() {
		if params.count < Self.maxParams {
			params.append(current ?? 0)
			colon.append(nextIsColon)
		}
		current = nil
	}

	private func param(_ i: Int, _ fallback: Int = 1) -> Int {
		i < params.count && params[i] > 0 ? params[i] : fallback
	}

	private func dispatchCSI(_ final: UInt8, _ screen: TerminalScreen) {
		if marker == 0x3F { return privateMode(final, screen) }
		if marker == 0x3E { // secondary device attributes
			if final == 0x63 { screen.onReply?(Array("\u{1B}[>0;0;0c".utf8)) }
			return
		}
		guard marker == 0, intermediates.isEmpty || final == 0x71 else { return }
		let n = param(0)
		switch final {
		case 0x40: screen.insertChars(n) // @
		case 0x41: screen.move(dx: 0, dy: -n) // A
		case 0x42, 0x65: screen.move(dx: 0, dy: n) // B e
		case 0x43, 0x61: screen.move(dx: n, dy: 0) // C a
		case 0x44: screen.move(dx: -n, dy: 0) // D
		case 0x45: screen.move(dx: 0, dy: n); screen.carriageReturn() // E
		case 0x46: screen.move(dx: 0, dy: -n); screen.carriageReturn() // F
		case 0x47, 0x60: screen.moveTo(row: screen.cursorRow, col: n - 1) // G `
		case 0x48, 0x66: screen.moveTo(row: n - 1, col: param(1) - 1) // H f
		case 0x49: screen.tab(n) // I
		case 0x4A: screen.eraseInDisplay(param(0, 0)) // J
		case 0x4B: screen.eraseInLine(param(0, 0)) // K
		case 0x4C: screen.insertLines(n) // L
		case 0x4D: screen.deleteLines(n) // M
		case 0x50: screen.deleteChars(n) // P
		case 0x53: screen.scroll(up: n) // S
		case 0x54: screen.scroll(down: n) // T
		case 0x58: screen.eraseChars(n) // X
		case 0x5A: screen.backTab(n) // Z
		case 0x62: // b: repeat the last character
			let c = screen.cursor
			let x = c.wrapPending ? c.x : c.x - 1
			if x >= 0, screen.grid[c.y].cells[x].scalar > 32 { for _ in 0..<min(n, 4096) { screen.put(screen.grid[c.y].cells[x].scalar) } }
		case 0x63: screen.onReply?(Array("\u{1B}[?62;22c".utf8)) // c
		case 0x64: screen.moveTo(row: n - 1, col: screen.cursor.x) // d
		case 0x67: screen.clearTabs(all: param(0, 0) == 3) // g
		case 0x68, 0x6C: // h l
			if param(0, 0) == 4 { screen.insertMode = final == 0x68 }
		case 0x6D: sgr(screen) // m
		case 0x6E: // n
			switch param(0, 0) {
			case 5: screen.onReply?(Array("\u{1B}[0n".utf8))
			case 6: screen.onReply?(Array("\u{1B}[\(screen.cursorRow + 1);\(screen.cursor.x + 1)R".utf8))
			default: break
			}
		case 0x72: // r
			screen.setScrollRegion(top: param(0) - 1, bottom: param(1, screen.rows) - 1)
		case 0x73: screen.saveCursor() // s
		case 0x75: screen.restoreCursor() // u
		case 0x74: // t
			if param(0, 0) == 18 { screen.onReply?(Array("\u{1B}[8;\(screen.rows);\(screen.cols)t".utf8)) }
		case 0x71: // q with a space: cursor shape
			guard intermediates == [0x20] else { break }
			let style = min(param(0, 0), 6)
			screen.cursorShape = [0, 0, 0, 1, 1, 2, 2][style]
			screen.cursorBlinks = style % 2 == 1 || style == 0
		default: break
		}
	}

	private func privateMode(_ final: UInt8, _ screen: TerminalScreen) {
		guard final == 0x68 || final == 0x6C else { return }
		let on = final == 0x68
		for mode in params {
			switch mode {
			case 1: screen.cursorKeysApplication = on
			case 6:
				screen.cursor.originMode = on
				screen.moveTo(row: 0, col: 0)
			case 7: screen.autoWrap = on
			case 25: screen.cursorVisible = on
			case 47, 1047: screen.setAlternate(on, saveCursor: false)
			case 1048: if on { screen.saveCursor() } else { screen.restoreCursor() }
			case 1049: screen.setAlternate(on, saveCursor: true)
			case 1000: screen.mouse = on ? .press : .off
			case 1002, 1003: screen.mouse = on ? .drag : .off
			case 1004: screen.focusReporting = on
			case 1006: screen.sgrMouse = on
			case 2004: screen.bracketedPaste = on
			default: break
			}
		}
	}

	// MARK: Colors

	private func sgr(_ screen: TerminalScreen) {
		if params.isEmpty { screen.cursor.pen.reset(); return }
		var i = 0
		while i < params.count {
			let p = params[i]
			i += 1
			switch p {
			case 0: screen.cursor.pen.reset()
			case 1: screen.cursor.pen.flags.insert(.bold)
			case 2: screen.cursor.pen.flags.insert(.dim)
			case 3: screen.cursor.pen.flags.insert(.italic)
			case 4:
				// 4:0 turns the underline off, other styles (4:3 curly) are drawn plain.
				let off = i < params.count && colon[i] && params[i] == 0
				if i < params.count, colon[i] { i += 1 }
				if off { screen.cursor.pen.flags.remove(.underline) } else { screen.cursor.pen.flags.insert(.underline) }
			case 7: screen.cursor.pen.flags.insert(.inverse)
			case 8: screen.cursor.pen.flags.insert(.hidden)
			case 9: screen.cursor.pen.flags.insert(.strike)
			case 21: screen.cursor.pen.flags.insert(.underline)
			case 22: screen.cursor.pen.flags.subtract([.bold, .dim])
			case 23: screen.cursor.pen.flags.remove(.italic)
			case 24: screen.cursor.pen.flags.remove(.underline)
			case 27: screen.cursor.pen.flags.remove(.inverse)
			case 28: screen.cursor.pen.flags.remove(.hidden)
			case 29: screen.cursor.pen.flags.remove(.strike)
			case 30...37: screen.cursor.pen.fg = .indexed(p - 30)
			case 38, 48:
				if let color = extendedColor(&i) {
					if p == 38 { screen.cursor.pen.fg = color } else { screen.cursor.pen.bg = color }
				}
			case 39: screen.cursor.pen.fg = .default
			case 40...47: screen.cursor.pen.bg = .indexed(p - 40)
			case 49: screen.cursor.pen.bg = .default
			case 90...97: screen.cursor.pen.fg = .indexed(p - 90 + 8)
			case 100...107: screen.cursor.pen.bg = .indexed(p - 100 + 8)
			default: break
			}
		}
	}

	/// The color after 38 or 48: `5;n` or `2;r;g;b`, with colons `5:n` or `2:r:g:b` (a color space id may precede r).
	private func extendedColor(_ i: inout Int) -> TerminalColor? {
		guard i < params.count else { return nil }
		let kind = params[i]
		i += 1
		var run = 0
		while i + run < params.count, colon[i + run] { run += 1 }
		switch kind {
		case 5 where i < params.count:
			defer { i += max(run, 1) }
			return .indexed(params[i])
		case 2 where run >= 3:
			defer { i += run }
			return .rgb(params[i + run - 3], params[i + run - 2], params[i + run - 1])
		case 2 where run == 0 && i + 2 < params.count:
			defer { i += 3 }
			return .rgb(params[i], params[i + 1], params[i + 2])
		default:
			return nil
		}
	}

	// MARK: Strings

	/// No control characters and no bidirectional overrides, which could disguise the title.
	private static func isTitleScalar(_ scalar: Unicode.Scalar) -> Bool {
		switch scalar.value {
		case 0..<0x20, 0x7F...0x9F, 0x200E...0x200F, 0x202A...0x202E, 0x2066...0x2069: false
		default: true
		}
	}

	private func endString(_ screen: TerminalScreen) {
		// Only the window title is used (OSC 0 and 2). Clipboard, links and the rest are ignored.
		guard let sep = string.firstIndex(of: 0x3B) ?? (string.isEmpty ? nil : string.endIndex),
		      let kind = Int(String(decoding: string[..<sep], as: UTF8.self)), kind == 0 || kind == 2 else { return }
		let text = sep < string.endIndex ? String(decoding: string[(sep + 1)...], as: UTF8.self) : ""
		var title = String.UnicodeScalarView()
		title.append(contentsOf: text.unicodeScalars.lazy.filter(Self.isTitleScalar).prefix(256))
		screen.onTitle?(String(title))
	}
}

extension Cell {
	/// SGR 0: the pen's colors and attributes (its character is never used).
	mutating func reset() {
		fg = .default
		bg = .default
		flags = []
	}
}
