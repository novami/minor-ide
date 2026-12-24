import AppKit

/// The language menu of the status bar, and the gutter's "copy path with line" commands.
extension DocumentWindow {
	/// Asks whether the choice holds for every file of the extension, nil language is plain text.
	func chooseLanguage(_ language: SyntaxLanguage?) {
		guard let url = document.url else {
			document.text.language = language
			shell.statusBar.update()
			return
		}
		let fileExtension = LanguageChoices.fileExtension(url.path)
		guard !fileExtension.isEmpty else { return applyLanguage(language, url: url, wholeExtension: false) }
		let alert = NSAlert()
		alert.messageText = Strings.statusBar.treatAs(language: language?.name ?? Strings.format.plainText)
		alert.addButton(withTitle: Strings.statusBar.allWithExtension(fileExtension: fileExtension))
		alert.addButton(withTitle: Strings.statusBar.onlyThisFile)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard response != .alertThirdButtonReturn else { return }
				self?.applyLanguage(language, url: url, wholeExtension: response == .alertFirstButtonReturn)
			}
		}
	}

	func forgetLanguageChoice() {
		guard let url = document.url else { return }
		LanguageChoices.forget(path: url.path)
		reloadLanguages()
	}

	private func applyLanguage(_ language: SyntaxLanguage?, url: URL, wholeExtension: Bool) {
		LanguageChoices.choose(language, path: url.path, wholeExtension: wholeExtension)
		reloadLanguages()
	}

	/// Every open file takes the language it now has.
	private func reloadLanguages() {
		for window in (NSApp.delegate as? AppDelegate)?.documents ?? [] {
			for pane in window.panes {
				let text = pane.document.text
				guard let path = pane.document.url?.path, !text.isSimplified else { continue }
				text.language = Languages.language(forPath: path)
				window.project?.inspectPHP(pane.document)
				window.project?.inspectSQL(pane.document)
			}
			window.project?.languageServers.scheduleSync()
			window.updateTitle()
		}
	}

	/// "Copy path:line" of the line clicked in the gutter.
	func lineMenuItems(line: Int, of url: URL) -> [NSMenuItem] {
		var paths = [(Strings.sidebar.copyPath, url.path)]
		if let root = project?.url.path, url.path.hasPrefix(root + "/") {
			paths.append((Strings.sidebar.copyRelativePath, String(url.path.dropFirst(root.count + 1))))
		}
		return paths.map { title, path in
			let item = NSMenuItem(title: title, action: #selector(copyLineReference(_:)), keyEquivalent: "")
			item.target = self
			item.representedObject = "\(path):\(line + 1)"
			return item
		}
	}

	@objc private func copyLineReference(_ sender: NSMenuItem) {
		guard let text = sender.representedObject as? String else { return }
		NSPasteboard.general.clearContents()
		NSPasteboard.general.setString(text, forType: .string)
	}
}
