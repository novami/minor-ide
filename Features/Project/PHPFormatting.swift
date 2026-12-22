import Foundation

/// The formatted text of a file, nil when it is to stay as it is. Gets the editor's text,
/// whether it is about to be saved and the time limit.
typealias LocalFormat = @MainActor (_ text: String, _ onSave: Bool, _ timeout: Double) async throws -> String?

@MainActor
enum PHPFormatting {
	/// The project is configured for a formatter that is not installed.
	struct Missing: LocalizedError {
		var errorDescription: String? { Strings.codeActions.formatterNotFound }
	}

	/// What formats a PHP file: the formatter of its trusted project, else the app itself. nil in
	/// Restricted Mode when the project has a configuration, which only its formatter can follow.
	static func formatter(for doc: FileDocument, in project: Project?) -> LocalFormat? {
		guard let file = doc.url, Language.id(forFile: file.lastPathComponent) == "php" else { return nil }
		let unit = doc.format.indentUnit
		guard let project, project.contains(file) else { return builtIn(unit) }
		guard project.isTrusted else { return PHPFormatter.configuration(in: project.url) == nil ? builtIn(unit) : nil }
		return { [weak project] text, onSave, timeout in
			guard let project else { return nil }
			// Libraries keep their style when saved.
			if onSave, project.paths.relative(file.standardizedFileURL.path)?.split(separator: "/").contains("vendor") == true { return nil }
			if await project.usesBuiltInPHPFormatter() { return try await builtIn(unit)(text, onSave, timeout) }
			return try await project.formatPHP(text, file: file, onSave: onSave, timeout: timeout)
		}
	}

	/// PSR-12 with the indentation of the file, only when asked for and never on save.
	private static func builtIn(_ unit: String) -> LocalFormat {
		{ text, onSave, _ in
			if onSave { return nil }
			switch await Task.detached(priority: .userInitiated, operation: { PHPLayout.format(text, unit: unit) }).value {
			case .success(let formatted): return formatted
			case .failure(.syntaxError): throw RPCError(code: 0, message: Strings.codeActions.formatterUnprocessedFile)
			case .failure(.template): throw RPCError(code: 0, message: Strings.codeActions.formatterTemplate)
			case .failure(.changedCode): throw RPCError(code: 0, message: Strings.codeActions.formatterChangedCode)
			}
		}
	}
}

extension Project {
	/// Whether the project has neither a configuration nor a formatter. In a container only the
	/// project's own copy counts.
	fileprivate func usesBuiltInPHPFormatter() async -> Bool {
		guard PHPFormatter.configuration(in: url) == nil else { return false }
		let (login, _) = await toolEnvironment()
		return PHPFormatter.plan(root: url, which: phpService == nil ? login.which : { _ in nil }) == nil
	}

	fileprivate func formatPHP(_ text: String, file: URL, onSave: Bool, timeout: Double) async throws -> String? {
		let (login, environment) = await toolEnvironment()
		var container: PHPContainer?
		if phpService != nil {
			switch await phpContainer(login: login, environment: environment) {
			case .success(let found): container = found
			case .failure(let failure): throw RPCError(code: 0, message: failure.message)
			}
		}
		// Trust may be gone by now. In a container the project's tool, else the one on its PATH.
		guard isTrusted else { return nil }
		let installed = container == nil ? login.which : { $0 }
		guard let plan = PHPFormatter.plan(root: url, which: installed) else {
			throw PHPFormatting.Missing()
		}
		let root = url, service = container
		let result = await withCheckedContinuation { done in
			DispatchQueue.global(qos: .userInitiated).async {
				done.resume(returning: PHPFormatter.format(text, file: file, plan: plan, root: root, environment: environment,
				                                           onSave: onSave, container: service, timeout: timeout))
			}
		}
		switch result {
		case .success(let formatted): return formatted
		case .failure(.noResult): throw RPCError(code: 0, message: Strings.codeActions.formatterNoResult)
		case .failure(.unprocessed): throw RPCError(code: 0, message: Strings.codeActions.formatterUnprocessedFile)
		case .failure(.output(let said)): throw RPCError(code: 0, message: said)
		}
	}
}
