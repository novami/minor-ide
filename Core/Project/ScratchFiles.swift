import Foundation

/// Files to try something in, outside every project: kept in the app's folder until the user deletes them.
nonisolated public enum ScratchFiles {
	public static var folder: URL { AppData.folder.appendingPathComponent("Scratches") }

	/// Names in the menu, extensions and the text a new file starts with.
	public static let kinds: [(name: String, ending: String, text: String)] = [
		("PHP", "php", "<?php\n\n"), ("Go", "go", "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tfmt.Println()\n}\n"), ("SQL", "sql", ""),
		("JSON", "json", ""), ("Markdown", "md", ""), ("JavaScript", "js", ""), ("HTML", "html", ""), ("Text", "txt", ""),
	]

	public static func contains(_ url: URL) -> Bool { url.standardizedFileURL.path.hasPrefix(folder.standardizedFileURL.path + "/") }

	/// The latest first.
	public static var all: [URL] {
		let found = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey], options: .skipsHiddenFiles)) ?? []
		func date(_ url: URL) -> Date { (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast }
		return found.map { ($0, date($0)) }.sorted { $0.1 > $1.1 }.map(\.0)
	}

	public static func make(ending: String, text: String) throws -> URL {
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
		for number in 1... {
			let url = folder.appendingPathComponent("scratch" + (number == 1 ? "" : "_\(number)") + "." + ending)
			do {
				// Never over a file that is there.
				try Data(text.utf8).write(to: url, options: .withoutOverwriting)
				return url
			} catch CocoaError.fileWriteFileExists { continue }
		}
		throw CocoaError(.fileWriteUnknown)
	}
}
