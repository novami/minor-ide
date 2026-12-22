import AppKit

/// Signs in to saved servers: the login of an SFTP server's SSH server, the questions of `ssh`
/// asked in alerts, and the saved password given only to the question of its own account.
@MainActor
enum ServerConnector {
	/// Another one only in a check of the running application (`--snapshot`).
	static var ssh = "/usr/bin/ssh"

	/// The server whose login `server` uses, nil when its link is broken.
	static func login(of server: RemoteServer, project: Project) -> RemoteServer? {
		server.endpoint(among: SavedList.scopes(project).flatMap { Servers.store($0).load() } + [server])
	}

	/// Signs in to `server` (an SSH server or an SFTP one) as saved or being edited. `password` is the
	/// typed one of the server itself, nil takes the saved one.
	static func open(_ server: RemoteServer, password: String?, project: Project) async throws -> RemoteLink {
		let saved = SavedList.scopes(project).flatMap { scope in Servers.store(scope).load().map { ($0, scope) } }
		let all = saved.map(\.0).filter { $0.id != server.id } + [server]
		guard let login = server.endpoint(among: all), !login.host.isEmpty else {
			throw DatabaseError(Strings.server.noLogin)
		}
		var secret = password
		if secret == nil, login.usesPassword, let scope = saved.first(where: { $0.0.id == login.id })?.1 {
			secret = await Servers.password(login, in: scope)
		}
		let (_, environment) = await ToolsModel.shared.processEnvironment()
		let name = server.name, answer = secret
		let account = login.user.isEmpty ? nil : login.user + "@" + login.host
		return try await RemoteLink.open(login, environment: environment, executable: ssh) { prompt in
			// Only the question of the account the server names is answered without asking.
			if prompt.kind == .password, login.usesPassword, let answer, !answer.isEmpty, let account,
			   prompt.text.hasPrefix(account + "'s password") {
				return SSHAnswer(answer)
			}
			return await SSHPromptAlert.ask(prompt, connection: name)
		}
	}

	/// The folder a connected server starts in: its remote folder, resolved on the server.
	/// Throws when the folder is missing.
	static func resolvedFolder(_ link: RemoteLink, folder: String) async throws -> String {
		let path = folder.trimmingCharacters(in: .whitespaces)
		let command = (path.isEmpty ? "" : "cd -- \(RemoteLink.word(path)) && ") + "pwd"
		guard let output = await link.run(command, timeout: 20) else {
			throw DatabaseError(Strings.database.connectionTimedOut)
		}
		let text = String(decoding: output.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
		guard output.status == 0, !text.isEmpty else {
			throw DatabaseError(Strings.server.folderMissing(folder: path))
		}
		return text
	}

	/// Opens a terminal tab with a shell on the server, in its remote folder.
	static func openTerminal(_ server: RemoteServer, project: Project, window: NSWindow?) {
		guard project.isTrusted, let terminal = (window?.delegate as? DocumentWindow)?.showTerminal() else { return }
		let saved = SavedList.scopes(project).flatMap { Servers.store($0).load() }
		guard let login = server.endpoint(among: saved + [server]), !login.host.isEmpty else { return }
		var shown = login
		// The folder is the SFTP server's own when it has one.
		if !server.remotePath.isEmpty { shown.remotePath = server.remotePath }
		Task {
			let (_, environment) = await ToolsModel.shared.processEnvironment()
			let command = ProjectRun.Command(title: server.name, executable: "/usr/bin/ssh",
			                                 arguments: RemoteLink.terminalArguments(shown), directory: project.url)
			terminal.run(command, environment: environment)
			terminal.focus()
		}
	}
}
