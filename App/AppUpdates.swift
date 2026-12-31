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
				reason.map { Strings.updates.failedText(version: version, reason: errorText($0)) } ?? Strings.updates.notStarted(version: version)
			},
			ok: Strings.common.ok,
			whatsNew: Strings.updates.whatsNew,
			releasePage: Strings.updates.releasePage,
			installedNotes: Strings.updates.notes
		))
		return updater
	}()

	/// Why an update failed, in the language of the app. MinorUpdater hands it over as an English text.
	nonisolated static func errorText(_ reason: String) -> String {
		/// What stands in `reason` in place of the sample value in the text of `error`.
		func value(_ error: UpdateError, _ sample: String) -> String? {
			let parts = error.localizedDescription.components(separatedBy: sample)
			guard parts.count == 2, reason.hasPrefix(parts[0]), reason.hasSuffix(parts[1]) else { return nil }
			return String(reason.dropFirst(parts[0].count).dropLast(parts[1].count))
		}
		if let status = value(.http(0), "0") { return Strings.updates.errorServer(status: status) }
		if let message = value(.adminFailed("?"), "?") { return Strings.updates.errorAdmin(reason: message) }
		if let path = value(.quarantineNotRemoved("?"), "?") { return Strings.updates.errorQuarantine(path: path) }
		if value(.signatureInvalid(0), "0") != nil || reason.hasPrefix("Refusing to download the update from ") { return Strings.updates.errorUnverified }
		if value(.assetMissing("?"), "?") != nil || value(.invalidRepository("?"), "?") != nil { return Strings.updates.errorRelease }
		return switch reason {
		case "Updates are disabled for unsigned builds": Strings.updates.unsignedBuild
		case UpdateError.digestMismatch.localizedDescription, UpdateError.digestMissing.localizedDescription,
		     UpdateError.archiveInvalid.localizedDescription, UpdateError.bundleMismatch.localizedDescription: Strings.updates.errorUnverified
		case UpdateError.notNewer.localizedDescription: Strings.updates.errorRelease
		case UpdateError.notWritable.localizedDescription: Strings.updates.errorNotWritable
		case UpdateError.adminCancelled.localizedDescription: Strings.updates.errorNoPassword
		case UpdateError.translocated.localizedDescription: Strings.updates.translocated
		default: reason
		}
	}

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
