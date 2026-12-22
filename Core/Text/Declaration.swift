import Foundation

/// The name a line declares (class, function, method, type), for the path bar. By the words
/// of the line only, so it works for PHP, Go and JavaScript without parsing.
nonisolated public enum Declaration {
	/// Functions and methods get `()`.
	public static func name(in line: String) -> String? {
		let pattern = #/^\s*(?:(?:public|private|protected|static|final|abstract|readonly|export|default|async)\s+)*(class|interface|trait|enum|function|func|type)\s+(?:\([^)]*\)\s*)?&?([\p{L}_$][\p{L}\p{N}_$]*)/#
		guard let match = line.firstMatch(of: pattern) else { return nil }
		return String(match.2) + (match.1 == "function" || match.1 == "func" ? "()" : "")
	}
}
