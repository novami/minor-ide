import Foundation

/// Where the application keeps its own files.
nonisolated public enum AppData {
	/// `~/Library/Application Support/MinorIDE`; a temporary folder in a test host, which
	/// would otherwise take over the session and the crash backups of the user.
	public static let folder: URL = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
		? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/MinorIDE")
		: FileManager.default.temporaryDirectory.appendingPathComponent("MinorIDE-tests-\(ProcessInfo.processInfo.processIdentifier)")
}
