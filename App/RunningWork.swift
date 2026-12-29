import AppKit

/// What a restart for an update would end. Unsaved documents have their own questions when the app quits.
extension AppDelegate {
	func confirmRestart() async -> Bool {
		let work = runningWork
		guard !work.isEmpty else { return true }
		let alert = Self.restartQuestion(work)
		guard let window = NSApp.keyWindow ?? NSApp.mainWindow, window.attachedSheet == nil else {
			return alert.runModal() == .alertFirstButtonReturn
		}
		return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
	}

	static func restartQuestion(_ work: [String]) -> NSAlert {
		let alert = NSAlert()
		alert.messageText = Strings.updates.restartQuestion
		alert.informativeText = Strings.updates.restartEnds + "\n" + work.prefix(8).map { "• " + $0 }.joined(separator: "\n")
			+ (work.count > 8 ? "\n…" : "")
		alert.addButton(withTitle: Strings.settings.restartNow)
		alert.addButton(withTitle: Strings.common.cancel)
		return alert
	}
}

extension Project {
	/// Names of what runs in the project now.
	var runningWork: [String] {
		var work = madeTerminal?.runningPrograms ?? []
		if debugger.state != .idle { work.append(Strings.updates.debugging) }
		if madeQuery?.isRunning == true { work.append(Strings.updates.databaseQuery) }
		return work
	}
}
