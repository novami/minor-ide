import Foundation

/// Turns any text into a name Git accepts for a branch: letters without diacritics, digits,
/// "/", ".", "-" and "_". Anything else becomes "-", and separators never repeat.
nonisolated public enum GitBranchName {
	/// `final` also drops what a name cannot end with. While typing it stays, more may follow.
	public static func sanitized(_ text: String, final: Bool = true) -> String {
		let latin = text.applyingTransform(StringTransform("Any-Latin; Latin-ASCII"), reverse: false) ?? text
		var name = ""
		for character in latin {
			let kept = character.isASCII && (character.isLetter || character.isNumber) || "/._-".contains(character)
			let next: Character = kept ? character : "-"
			switch next {
			case "-", "_":
				if let last = name.last, !"-_/".contains(last) { name.append(next) }
			case ".":
				if let last = name.last, !"./".contains(last) { name.append(next) }
			case "/":
				while let last = name.last, "-_.".contains(last) { name.removeLast() }
				if let last = name.last, last != "/" { name.append(next) }
			default:
				name.append(next)
			}
		}
		guard final else { return name }
		while true {
			if let last = name.last, "-_./".contains(last) {
				name.removeLast()
			} else if name.hasSuffix(".lock") {
				name.removeLast(5)
			} else {
				return name
			}
		}
	}
}
