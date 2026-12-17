import AppKit
import MinorUpdater

/// The one updater of the app (checks GitHub Releases, see MinorUpdater).
enum AppUpdates {
	static let updater: Updater = {
		let updater = Updater()
		// A restart for an update must not interrupt unsaved work.
		updater.canInstallNow = { (NSApp.delegate as? AppDelegate)?.hasUnsavedDocuments != true }
		updater.presentNotices(labels: UpdateNoticeLabels(
			installedTitle: Strings.updates.installedTitle,
			installedText: { old, new in Strings.updates.installedText(old: old, new: new) },
			failedTitle: Strings.updates.failedTitle,
			failedText: { version, reason in
				reason.map { Strings.updates.failedText(version: version, reason: $0) } ?? Strings.updates.notStarted(version: version)
			},
			ok: Strings.common.ok,
			whatsNew: Strings.updates.whatsNew,
			releasePage: Strings.updates.releasePage,
			installedNotes: Strings.updates.notes
		))
		return updater
	}()
}
