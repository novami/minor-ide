import AppKit
import MinorUpdater

/// The one updater of the app (checks GitHub Releases, see MinorUpdater).
enum AppUpdates {
	static let updater: Updater = {
		let updater = Updater()
		// A restart for an update must not interrupt unsaved work.
		updater.canInstallNow = { (NSApp.delegate as? AppDelegate)?.hasUnsavedDocuments != true }
		return updater
	}()
}
