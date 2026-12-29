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
		let names = work.prefix(8).joined(separator: ", ") + (work.count > 8 ? "…" : "")
		alert.setWideText(Strings.updates.restartEnds(work: names))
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
