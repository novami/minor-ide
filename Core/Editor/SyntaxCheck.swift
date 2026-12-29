import AppKit

/// Problems of a PHP, NEON or Latte document found by the built-in parsers, checked off the main thread
/// shortly after the text changes: syntax errors, or what `phpInspection` reports for PHP
/// without them. Nothing runs, so it works in Restricted Mode too.
extension TextDocument {
	/// Posted (object: the document) when the errors change or an editor of a checked
	/// document goes away.
	public static let syntaxCheckDidChange = Notification.Name("TextDocumentSyntaxCheckDidChange")

	/// The document's problems come from the built-in parser.
	public var checksSyntax: Bool { Self.isChecked(language) }

	/// Only the names in statements of its strings are checked here, the rest is up to a language server.
	var checksStatements: Bool { language?.name == SyntaxLanguage.go.name && sqlFileInspection != nil }

	private static func isChecked(_ language: SyntaxLanguage?) -> Bool { checker(language) != nil }

	/// Who reports the problems of the built-in checks. Also the names of their languages.
	static let builtInSources = [PHPSyntaxCheck.source, NEONSyntaxCheck.source, LatteSyntaxCheck.source, SQLCheck.source, "YAML", "JSON"]

	/// The language's name when it has a built-in check. It is the source of its problems.
	private static func checker(_ language: SyntaxLanguage?) -> String? {
		builtInSources.first { $0 == language?.name }
	}

	func languageDidChange(from old: SyntaxLanguage?) {
		if old?.name == SyntaxLanguage.go.name { setDiagnostics([], from: SQLCheck.source) }
		guard Self.checker(language) != Self.checker(old) else { return }
		showsDiagnostics = checksSyntax
		if checksSyntax {
			scheduleSyntaxCheck()
		} else {
			syntaxCheck?.cancel()
			setDiagnostics([])
			postSyntaxCheckChange()
		}
		if old?.name == PHPSyntaxCheck.source { setInlayHints([]) }
	}

	func scheduleSyntaxCheck(after delay: Duration = .zero) {
		guard checksSyntax || checksStatements else { return }
		syntaxCheck?.cancel()
		syntaxCheck = Task { [weak self] in
			if delay > .zero { try? await Task.sleep(for: delay) }
			guard !Task.isCancelled, let rope = self?.rope, let version = self?.version else { return }
			if self?.language?.name == NEONSyntaxCheck.source {
				let inspect = self?.neonInspection
				let (error, inspections) = await Task.detached(priority: .utility) {
					let source = rope.bytes(in: 0..<rope.byteCount)
					let error = NEONParser.firstError(in: source)
					let inspections = error == nil ? inspect?(source) ?? [] : []
					return (error, Array(inspections.prefix(PHPSyntaxCheck.limit)))
				}.value
				// Edited meanwhile: checked again later.
				guard !Task.isCancelled, let self, self.version == version else { return }
				let syntax = error.map { [NEONSyntaxCheck.diagnostic($0, in: rope)] } ?? []
				report(syntax + inspections.map { $0.diagnostic(source: NEONSyntaxCheck.source) })
				return
			}
			if self?.language?.name == LatteSyntaxCheck.source {
				let inspect = self?.latteInspection
				let source = rope.bytes(in: 0..<rope.byteCount)
				let problem = await Task.detached(priority: .utility) {
					LatteTemplate(source: source).problem
				}.value
				let inspections = problem == nil ? await inspect?(source) ?? [] : []
				// Edited meanwhile: checked again later.
				guard !Task.isCancelled, let self, self.version == version else { return }
				report((problem.map { [LatteSyntaxCheck.diagnostic($0)] } ?? [])
					+ Array(inspections.prefix(PHPSyntaxCheck.limit)).map { $0.diagnostic(source: LatteSyntaxCheck.source) })
				return
			}
			if let name = self?.language?.name, name == "YAML" || name == "JSON" {
				let check = self?.dataCheck ?? DataCheck(path: "", read: { _ in nil })
				let problems = await Task.detached(priority: .utility) {
					check.problems(in: rope.bytes(in: 0..<rope.byteCount), yaml: name == "YAML")
				}.value
				guard !Task.isCancelled, let self, self.version == version else { return }
				report(problems.prefix(PHPSyntaxCheck.limit).map { $0.diagnostic(source: name) })
				return
			}
			if self?.checksStatements == true {
				let names = await self?.sqlFileInspection?(rope) ?? []
				guard !Task.isCancelled, let self, self.version == version, checksStatements else { return }
				let had = diagnostics.contains { $0.source == SQLCheck.source }
				guard had || !names.isEmpty else { return }
				if !names.isEmpty { showsDiagnostics = true }
				setDiagnostics(names.prefix(PHPSyntaxCheck.limit).map { $0.diagnostic(source: SQLCheck.source) }, from: SQLCheck.source)
				return postSyntaxCheckChange()
			}
			if self?.language?.name == SQLCheck.source {
				let names = await self?.sqlFileInspection?(rope) ?? []
				guard !Task.isCancelled, let self, self.version == version, language?.name == SQLCheck.source else { return }
				report(names.prefix(PHPSyntaxCheck.limit).map { $0.diagnostic(source: SQLCheck.source) })
				return
			}
			let inspect = self?.phpInspection, inspectServices = self?.serviceInspection, findHints = EditorView.showsInlayHints ? self?.phpHints : nil
			let readsSQL = self?.sqlInspection != nil
			let (errors, inspections, hints, statements) = await Task.detached(priority: .utility) {
				let tree = PHPParser.parse(rope.bytes(in: 0..<rope.byteCount))
				let errors = PHPSyntaxCheck.problems(in: tree)
				// A tree with errors may miss uses of a name.
				var inspections = errors.isEmpty ? inspect?(tree) ?? [] : []
				if errors.isEmpty, let inspectServices { inspections += await inspectServices(tree) }
				return (errors, Array(inspections.prefix(PHPSyntaxCheck.limit)), errors.isEmpty ? findHints?(tree) : nil,
				        readsSQL && errors.isEmpty ? EmbeddedSQL.all(in: tree) : [])
			}.value
			let names = statements.isEmpty ? [] : await self?.sqlInspection?(statements) ?? []
			// Edited meanwhile: checked again later.
			guard !Task.isCancelled, let self, self.version == version, checksSyntax else { return }
			// Those of the last correct code stay while a line is being written.
			if let hints { setInlayHints(hints) }
			report(errors.map(\.diagnostic) + inspections.map { $0.diagnostic(source: PHPSyntaxCheck.source) }
				+ names.prefix(PHPSyntaxCheck.limit).map { $0.diagnostic(source: PHPSyntaxCheck.source) })
		}
	}

	/// Replaces the problems of the built-in check.
	private func report(_ found: [EditorDiagnostic]) {
		guard hasDiagnostics || !found.isEmpty else { return }
		let external = diagnostics.filter { !Self.builtInSources.contains($0.source ?? "") }
		setDiagnostics(withoutRepeats(found + external))
		postSyntaxCheckChange()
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
	/// The unexpected token, shortened. Empty at the end of the file.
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
		case .unexpected: token.isEmpty ? Strings.syntax.unexpectedEnd : Strings.syntax.unexpected(token: token)
		case .unterminatedString: Strings.syntax.unterminatedString
		case .unterminatedComment: Strings.syntax.unterminatedComment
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
		case "end of string": Strings.syntax.unterminatedString
		default: Strings.phpSyntax.expected(token: what)
		}
	}
}

enum NEONSyntaxCheck {
	/// Who reports the problems. Also the language's name.
	nonisolated static let source = "NEON"

	static func diagnostic(_ error: NEONError, in rope: Rope) -> EditorDiagnostic {
		let token = String(String(decoding: rope.bytes(in: error.range), as: UTF8.self).prefix(40))
		let message = switch error.code {
		case .unexpected where token.isEmpty: Strings.syntax.unexpectedEnd
		case .unexpected where token.hasPrefix("\n"): Strings.neonSyntax.unexpectedLineEnd
		case .unexpected: Strings.syntax.unexpected(token: token)
		case .unterminatedString: Strings.syntax.unterminatedString
		case .invalidEscape: Strings.neonSyntax.invalidEscape(token: token)
		case .badIndentation: Strings.neonSyntax.badIndentation
		case .mixedIndentation: Strings.neonSyntax.mixedIndentation
		case .unacceptableKey: Strings.neonSyntax.unacceptableKey
		case .duplicateKey(let name): Strings.neonSyntax.duplicateKey(name: name)
		case .tooDeep: Strings.neonSyntax.tooDeep
		}
		return EditorDiagnostic(range: error.range, severity: error.code == .tooDeep ? .warning : .error, message: message, source: source)
	}
}

enum LatteSyntaxCheck {
	/// Who reports the problems. Also the language's name.
	nonisolated static let source = "Latte"

	static func diagnostic(_ problem: LatteTemplate.Problem) -> EditorDiagnostic {
		/// `{/}` has no name to show.
		func closing(_ name: String) -> String { "{/\(name)}" }
		let message = switch problem.code {
		case .unterminatedTag: Strings.latteSyntax.unterminatedTag
		case .unterminatedComment: Strings.syntax.unterminatedComment
		case .unclosed(let name): Strings.latteSyntax.unclosed(tag: "{\(name)}", closing: closing(name))
		case .unopened(let name): Strings.latteSyntax.unopened(tag: closing(name))
		case .mismatched(let found, let expected): Strings.latteSyntax.mismatched(found: closing(found), expected: closing(expected))
		}
		return EditorDiagnostic(range: problem.range, severity: .error, message: message, source: source)
	}
}

private extension SQLCheck.Problem {
	@MainActor func diagnostic(source: String) -> EditorDiagnostic {
		let message = switch (kind, isByMigrations) {
		case (.unknownTable, false): Strings.phpSyntax.unknownTable(name: name)
		case (.unknownTable, true): Strings.migrations.unknownTable(name: name)
		case (.unknownColumn(let table?), false): Strings.phpSyntax.unknownColumn(table: table, name: name)
		case (.unknownColumn(let table?), true): Strings.migrations.unknownColumn(table: table, name: name)
		case (.unknownColumn(nil), false): Strings.phpSyntax.unknownColumnAnywhere(name: name)
		case (.unknownColumn(nil), true): Strings.migrations.unknownColumnAnywhere(name: name)
		}
		return EditorDiagnostic(range: range, severity: .warning, message: message, source: source)
	}
}

private extension DataProblem {
	@MainActor func diagnostic(source: String) -> EditorDiagnostic {
		var severity = EditorDiagnostic.Severity.error
		let message: String
		switch kind {
		case .unexpected(let token): message = Strings.syntax.unexpected(token: token)
		case .unexpectedEnd: message = Strings.syntax.unexpectedEnd
		case .unterminatedString: message = Strings.syntax.unterminatedString
		case .tab: message = Strings.dataSyntax.tab
		case .indentation: message = Strings.neonSyntax.badIndentation
		case .tooDeep: (message, severity) = (Strings.neonSyntax.tooDeep, .warning)
		case .duplicateKey(let name): message = Strings.neonSyntax.duplicateKey(name: name)
		case .unknownKey(let name, let known?): (message, severity) = (Strings.dataSyntax.misspelledKey(name: name, known: known), .warning)
		// The tool may be newer than what is known here.
		case .unknownKey(let name, nil): (message, severity) = (Strings.dataSyntax.unknownKey(name: name), .information)
		case .missingKey(let name): (message, severity) = (Strings.dataSyntax.missingKey(name: name), .warning)
		case .wrongType(let expected):
			let names = expected.map { type in
				switch type {
				case "object": Strings.dataSyntax.typeObject
				case "array": Strings.dataSyntax.typeArray
				case "boolean": "true / false"
				case "number", "integer": Strings.dataSyntax.typeNumber
				case "string": Strings.dataSyntax.typeString
				default: type
				}
			}
			(message, severity) = (Strings.dataSyntax.wrongType(types: names.joined(separator: ", ")), .warning)
		case .notOneOf(let values): (message, severity) = (Strings.dataSyntax.notOneOf(values: values.prefix(12).joined(separator: ", ") + (values.count > 12 ? "…" : "")), .warning)
		}
		return EditorDiagnostic(range: range, severity: severity, message: message, source: source)
	}
}

private extension PHPInspection {
	@MainActor func diagnostic(source: String) -> EditorDiagnostic {
		let message = switch kind {
		case .unusedImport: Strings.phpSyntax.unusedImport(name: name)
		case .unknownClass: Strings.phpSyntax.unknownClass(name: name)
		case .unknownFunction: Strings.phpSyntax.unknownFunction(name: name)
		case .unknownMethod: Strings.phpSyntax.unknownMethod(name: name)
		case .unknownProperty: Strings.phpSyntax.unknownProperty(name: name)
		case .missingArguments: Strings.phpSyntax.missingArguments(name: name, limit: limit, passed: count)
		case .extraArguments: Strings.phpSyntax.extraArguments(name: name, limit: limit, passed: count)
		case .unusedVariable: Strings.phpSyntax.unusedVariable(name: name)
		case .unusedPrivate: Strings.phpSyntax.unusedPrivate(name: name)
		case .unknownConstant: Strings.phpSyntax.unknownConstant(name: name)
		case .missingValue: Strings.phpSyntax.missingValue(name: name)
		case .partialValue: Strings.phpSyntax.partialValue(name: name)
		case .wrongArgument: Strings.phpSyntax.wrongArgument(position: count, name: name, expected: expected, given: detail)
		case .wrongReturn: Strings.phpSyntax.wrongReturn(name: name, expected: expected, given: detail)
		case .deprecated: Strings.phpSyntax.deprecated(name: name)
		case .unknownPresenter: Strings.phpSyntax.unknownPresenter(name: name)
		case .unknownAction: Strings.phpSyntax.unknownAction(name: name)
		case .unknownSignal: Strings.phpSyntax.unknownSignal(name: name)
		case .unknownComponent: Strings.phpSyntax.unknownComponent(method: "createComponent" + name.prefix(1).uppercased() + name.dropFirst(), name: name)
		case .unknownField: Strings.phpSyntax.unknownField(form: detail, name: name)
		case .unknownTemplate: Strings.phpSyntax.unknownTemplate(name: name)
		case .unknownBlock: Strings.phpSyntax.unknownBlock(name: name)
		case .unknownFilter: Strings.phpSyntax.unknownFilter(name: name)
		case .missingService: Strings.phpSyntax.missingService(name: name)
		case .ambiguousService: Strings.phpSyntax.ambiguousService(name: name, services: detail)
		}
		let unused = [.unusedImport, .unusedVariable, .unusedPrivate].contains(kind)
		// PHPStan's identifiers, so that it does not list the same name twice.
		let code: String? = switch kind {
		case .unusedImport, .unusedVariable, .unusedPrivate, .deprecated: nil
		case .unknownConstant: "classConstant.notFound"
		case .missingValue, .partialValue: "variable.undefined"
		case .wrongArgument: "argument.type"
		case .wrongReturn: "return.type"
		case .unknownClass: "class.notFound"
		case .unknownFunction: "function.notFound"
		case .unknownMethod: "method.notFound"
		case .unknownProperty: "property.notFound"
		case .missingArguments, .extraArguments: "arguments.count"
		case .unknownPresenter, .unknownAction, .unknownSignal, .unknownComponent, .unknownField, .unknownTemplate, .unknownBlock, .unknownFilter,
		     .missingService, .ambiguousService: nil
		}
		return EditorDiagnostic(range: range, severity: unused || kind == .deprecated ? .information : .warning, message: message,
		                        source: source, code: code, unnecessary: unused)
	}
}
