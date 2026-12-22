import AppKit

/// Asks the user what an SSH tunnel needs to know.
@MainActor
enum SSHPromptAlert {
	/// What `ssh` says when it refuses a server whose key it does not know (or that changed).
	nonisolated static let unknownHostKey = "Host key verification failed"

	/// Asks about the unknown key of every SSH server among `addresses`. True when one was
	/// added to `known_hosts`, so the command is worth another try.
	static func trustHosts(of addresses: [String], environment: [String: String], cancel: CancelToken,
	                       over parent: NSWindow?) async -> Bool {
		var logins: [SSHLogin] = []
		for login in addresses.compactMap({ SSHLogin(gitAddress: $0) }) where !logins.contains(login) {
			logins.append(login)
		}
		var added = false
		for login in logins where !cancel.isCancelled {
			let trusted = try? await SSHForward.trustHost(login, environment: environment, cancel: cancel) { prompt in
				await ask(prompt, connection: login.host, over: parent) != nil
			}
			if trusted == true { added = true }
		}
		return added
	}

	/// nil when the user gives up.
	static func ask(_ prompt: SSHPrompt, connection: String, over parent: NSWindow? = nil) async -> SSHAnswer? {
		let alert = NSAlert()
		let field = NSSecureTextField(frame: NSRect(x: 0, y: 28, width: 280, height: 24))
		field.keepOnOneLine()
		let remember = NSButton(checkboxWithTitle: Strings.database.rememberSecret, target: nil, action: nil)
		if prompt.kind == .hostKey {
			alert.messageText = Strings.database.trustHostQuestion(name: connection)
			// The words of ssh with the fingerprint, without its closing question.
			let words = prompt.text.components(separatedBy: "\nAre you sure").first ?? prompt.text
			alert.informativeText = words + "\n\n" + Strings.database.trustHostInfo
			// Return must not trust a key by accident.
			alert.addButton(withTitle: Strings.database.trustAndConnect).keyEquivalent = ""
		} else {
			alert.messageText = switch prompt.kind {
			case .password: Strings.database.sshPasswordTitle(name: connection)
			case .passphrase: Strings.database.sshPassphraseTitle(name: connection)
			default: Strings.database.sshOtherTitle(name: connection)
			}
			alert.informativeText = prompt.text
			alert.addButton(withTitle: Strings.database.connect)
			let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 52))
			accessory.addSubview(field)
			if prompt.kind != .other {
				remember.frame = NSRect(x: 0, y: 0, width: 280, height: 20)
				accessory.addSubview(remember)
			}
			alert.accessoryView = accessory
			alert.window.initialFirstResponder = field
		}
		alert.addButton(withTitle: Strings.common.cancel)
		let response: NSApplication.ModalResponse
		if let window = parent ?? NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil {
			response = await alert.beginSheetModal(for: window)
		} else {
			response = alert.runModal()
		}
		guard response == .alertFirstButtonReturn else { return nil }
		return SSHAnswer(field.stringValue, remember: remember.state == .on)
	}
}
