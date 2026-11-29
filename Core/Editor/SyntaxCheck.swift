import AppKit

/// Problems of a PHP document found by the built-in parser, checked off the main thread
/// shortly after the text changes: syntax errors, or what `phpInspection` reports for code
/// without them. Nothing runs, so it works in Restricted Mode too.
extension TextDocument {
	/// Posted (object: the document) when the errors change or an editor of a checked
	/// document goes away.
	public static let syntaxCheckDidChange = Notification.Name("TextDocumentSyntaxCheckDidChange")

	/// The document's problems come from the built-in parser.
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
			let inspect = self?.phpInspection
			let (errors, inspections) = await Task.detached(priority: .utility) {
				let tree = PHPParser.parse(rope.bytes(in: 0..<rope.byteCount))
				let errors = PHPSyntaxCheck.problems(in: tree)
				// A tree with errors may miss uses of a name.
				let inspections = errors.isEmpty ? inspect?(tree) ?? [] : []
				return (errors, Array(inspections.prefix(PHPSyntaxCheck.limit)))
			}.value
			// Edited meanwhile: checked again later.
			guard !Task.isCancelled, let self, self.version == version, checksSyntax else { return }
			let found = errors.map(\.diagnostic) + inspections.map(\.diagnostic)
			guard hasDiagnostics || !found.isEmpty else { return }
			let external = diagnostics.filter { $0.source != PHPSyntaxCheck.source }
			setDiagnostics(withoutRepeats(found + external))
			postSyntaxCheckChange()
		}
	}

	func postSyntaxCheckChange() {
		NotificationCenter.default.post(name: Self.syntaxCheckDidChange, object: self)
	}
}

/// One syntax error, before it gets its message.
nonisolated struct PHPSyntaxCheck: Sendable {
	/// A file full of problems shows only the first ones.
	static let limit = 100
	/// Who reports the problems of the built-in parser and index.
	static let source = "PHP"

	let code: PHPDiagnostic.Code
	let range: Range<Int>
	/// The unexpected token, shortened; empty at the end of the file.
	let token: String

	static func problems(in tree: PHPSyntaxTree) -> [PHPSyntaxCheck] {
		let source = tree.source
		var found = tree.diagnostics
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
		return EditorDiagnostic(range: range, severity: severity, message: message, source: Self.source)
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

private extension PHPInspection {
	@MainActor var diagnostic: EditorDiagnostic {
		let message = switch kind {
		case .unusedImport: Strings.phpSyntax.unusedImport(name: name)
		case .unknownClass: Strings.phpSyntax.unknownClass(name: name)
		case .unknownFunction: Strings.phpSyntax.unknownFunction(name: name)
		}
		let unused = kind == .unusedImport
		// PHPStan's identifiers, so that it does not list the same name twice.
		let code: String? = switch kind {
		case .unusedImport: nil
		case .unknownClass: "class.notFound"
		case .unknownFunction: "function.notFound"
		}
		return EditorDiagnostic(range: range, severity: unused ? .information : .warning, message: message,
		                        source: PHPSyntaxCheck.source, code: code, unnecessary: unused)
	}
}
