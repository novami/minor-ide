import AppKit
import MinorUpdater
import Observation

/// The one updater of the app (checks GitHub Releases, see MinorUpdater).
enum AppUpdates {
	static let updater: Updater = {
		let updater = Updater()
		updater.confirmRestart = { await (NSApp.delegate as? AppDelegate)?.confirmRestart() ?? true }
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

	/// The offered version or its reminder changed.
	static let didChange = Notification.Name("AppUpdatesDidChange")

	static func start() {
		observe()
		updater.startAutomaticChecks()
	}

	/// The user's click on the offer.
	static func restart() { Task { await updater.restartAndUpdate() } }

	static func observe() {
		withObservationTracking {
			_ = (updater.waiting, updater.showsReminder)
		} onChange: {
			// Called before the change.
			Task { @MainActor in
				NotificationCenter.default.post(name: didChange, object: nil)
				observe()
			}
		}
	}
}
