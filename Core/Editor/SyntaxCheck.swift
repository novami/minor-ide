import AppKit

/// Syntax errors of a PHP document from the built-in parser, checked off the main thread
/// shortly after the text changes. Nothing runs, so it works in Restricted Mode too.
extension TextDocument {
	/// Posted (object: the document) when the errors change or an editor of a checked
	/// document goes away.
	public static let syntaxCheckDidChange = Notification.Name("TextDocumentSyntaxCheckDidChange")

	/// The document's errors come from the built-in parser.
	public var checksSyntax: Bool { Self.isChecked(language) }

	private static func isChecked(_ language: SyntaxLanguage?) -> Bool { language?.name == SyntaxLanguage.php.name }

	func languageDidChange(from old: SyntaxLanguage?) {
		guard checksSyntax != Self.isChecked(old) else { return }
		showsDiagnostics = checksSyntax
		if checksSyntax {
			scheduleSyntaxCheck()
		} else {
			syntaxCheck?.cancel()
			setDiagnostics([])
			postSyntaxCheckChange()
		}
	}

	func scheduleSyntaxCheck(after delay: Duration = .zero) {
		guard checksSyntax else { return }
		syntaxCheck?.cancel()
		syntaxCheck = Task { [weak self] in
			if delay > .zero { try? await Task.sleep(for: delay) }
			guard !Task.isCancelled, let rope = self?.rope, let version = self?.version else { return }
			let found = await Task.detached(priority: .utility) {
				PHPSyntaxCheck.problems(in: rope.bytes(in: 0..<rope.byteCount))
			}.value
			// Edited meanwhile: checked again later.
			guard !Task.isCancelled, let self, self.version == version, checksSyntax else { return }
			guard hasDiagnostics || !found.isEmpty else { return }
			setDiagnostics(found.map(\.diagnostic))
			postSyntaxCheckChange()
		}
	}

	func postSyntaxCheckChange() {
		NotificationCenter.default.post(name: Self.syntaxCheckDidChange, object: self)
	}
}

/// One syntax error, before it gets its message.
nonisolated struct PHPSyntaxCheck: Sendable {
	/// A file full of errors shows only the first ones.
	static let limit = 100

	let code: PHPDiagnostic.Code
	let range: Range<Int>
	/// The unexpected token, shortened; empty at the end of the file.
	let token: String

	static func problems(in source: [UInt8]) -> [PHPSyntaxCheck] {
		var found = PHPParser.parse(source).diagnostics
		// "Unexpected" right after a missing token is the same mistake.
		for i in found.indices.dropFirst().reversed() where found[i].code == .unexpected {
			guard case .expected = found[i - 1].code,
			      source[Int(found[i - 1].end)..<Int(found[i].start)].allSatisfy({ UnicodeScalar($0).properties.isWhitespace }) else { continue }
			found.remove(at: i)
		}
		return found.prefix(limit).map { d in
			let range = Int(d.start)..<Int(d.end)
			let token = d.code == .unexpected ? String(String(decoding: source[range], as: UTF8.self).prefix(40)) : ""
			return PHPSyntaxCheck(code: d.code, range: range, token: token)
		}
	}

	@MainActor var diagnostic: EditorDiagnostic {
		// Limits of the check are not errors of the code.
		let severity: EditorDiagnostic.Severity = code == .timeLimit || code == .tooDeep ? .warning : .error
		return EditorDiagnostic(range: range, severity: severity, message: message, source: "PHP")
	}

	@MainActor private var message: String {
		switch code {
		case .expected(let what): Self.expected(what)
		case .unexpected: token.isEmpty ? Strings.phpSyntax.unexpectedEnd : Strings.phpSyntax.unexpected(token: token)
		case .unterminatedString: Strings.phpSyntax.unterminatedString
		case .unterminatedComment: Strings.phpSyntax.unterminatedComment
		case .tooDeep: Strings.phpSyntax.tooDeep
		case .timeLimit: Strings.phpSyntax.timeLimit
		}
	}

	/// The parser names a missing token as it is written and a construct in English.
	@MainActor private static func expected(_ what: String) -> String {
		switch what {
		case "type": Strings.phpSyntax.expectedType
		case "declaration": Strings.phpSyntax.expectedDeclaration
		case "member": Strings.phpSyntax.expectedMember
		case "name": Strings.phpSyntax.expectedName
		case "variable": Strings.phpSyntax.expectedVariable
		case "expression": Strings.phpSyntax.expectedExpression
		case "statement": Strings.phpSyntax.expectedStatement
		case "class name": Strings.phpSyntax.expectedClassName
		case "offset": Strings.phpSyntax.expectedOffset
		case "end of string": Strings.phpSyntax.unterminatedString
		default: Strings.phpSyntax.expected(token: what)
		}
	}
}
