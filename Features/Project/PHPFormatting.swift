import Foundation

/// The formatted text of a file, nil when it is to stay as it is. Gets the editor's text,
/// whether it is about to be saved and the time limit.
typealias LocalFormat = @MainActor (_ text: String, _ onSave: Bool, _ timeout: Double) async throws -> String?

extension Project {
	/// The formatter of a PHP file of a trusted project.
	func phpFormatter(for doc: FileDocument) -> LocalFormat? {
		guard isTrusted, let file = doc.url, contains(file), Language.id(forFile: file.lastPathComponent) == "php" else { return nil }
		return { [weak self] text, onSave, timeout in
			guard let self else { return nil }
			// Libraries keep their style when saved.
			if onSave, paths.relative(file.standardizedFileURL.path)?.split(separator: "/").contains("vendor") == true { return nil }
			return try await formatPHP(text, file: file, onSave: onSave, timeout: timeout)
		}
	}

	private func formatPHP(_ text: String, file: URL, onSave: Bool, timeout: Double) async throws -> String? {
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
			throw RPCError(code: 0, message: Strings.codeActions.formatterNotFound)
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
