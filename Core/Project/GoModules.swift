import Foundation

/// Where the Go modules of a project are. The code may lie in a folder of a project in several
/// languages (`backend/go.mod`).
nonisolated enum GoModules {
	/// Menus ask often, so only so many folders are read.
	private static let maxDepth = 3, maxFolders = 300
	private static let skipped: Set<String> = ["vendor", "node_modules", "testdata"]

	/// Relative folders with a module, "" for the project itself. A module in the root stands for the
	/// whole project with those its `go.work` names, another one inside it (tools, examples) is left out.
	static func folders(_ root: URL) -> [String] {
		if exists(root) { return [""] + workspace(root) }
		var found: [String] = [], level = [""], read = 0
		for _ in 0..<maxDepth {
			var next: [String] = []
			for folder in level {
				guard read < maxFolders else { return found.sorted() }
				read += 1
				let url = folder.isEmpty ? root : root.appendingPathComponent(folder)
				let items = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? []
				// A symbolic link is no directory here, so it cannot lead out of the project.
				for item in items where (try? item.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true && !skipped.contains(item.lastPathComponent) {
					let path = (folder.isEmpty ? "" : folder + "/") + item.lastPathComponent
					if exists(item) { found.append(path) } else { next.append(path) }
				}
			}
			level = next.sorted()
		}
		return found.sorted()
	}

	/// The other modules of the project that `go.work` in the root uses.
	private static func workspace(_ root: URL) -> [String] {
		guard let text = BoundedRead.text(root.appendingPathComponent("go.work")) else { return [] }
		var found: Set<String> = [], isInside = false
		for line in text.split(whereSeparator: \.isNewline) {
			var words = line.components(separatedBy: "//")[0].split(whereSeparator: \.isWhitespace)
			if words.first == "use" {
				words.removeFirst()
				isInside = words.first == "("
				if isInside { words.removeFirst() }
			} else if !isInside {
				continue
			}
			if words.last == ")" { (words, isInside) = (Array(words.dropLast()), false) }
			for word in words {
				let folder = word.trimmingCharacters(in: ["\"", "/"]).replacing(#/^\.\//#, with: "")
				guard !folder.isEmpty, folder != ".", !folder.split(separator: "/").contains(".."), exists(root.appendingPathComponent(folder)) else { continue }
				found.insert(folder)
			}
		}
		return found.sorted()
	}

	/// The closest module at or above a relative folder, nil when it is in none.
	static func folder(of folder: String, root: URL) -> String? {
		var folder = folder
		while true {
			if exists(folder.isEmpty ? root : root.appendingPathComponent(folder)) { return folder }
			if folder.isEmpty { return nil }
			folder = (folder as NSString).deletingLastPathComponent
		}
	}

	/// The folder of the closest module at or above `directory`, the root when there is none.
	static func base(of directory: URL, root: URL) -> URL {
		let path = directory.standardizedFileURL.path, top = root.standardizedFileURL.path
		guard path.hasPrefix(top + "/"), let found = folder(of: String(path.dropFirst(top.count + 1)), root: root), !found.isEmpty else { return root }
		return root.appendingPathComponent(found)
	}

	/// The import path the module in `folder` declares.
	static func name(_ folder: URL) -> String? {
		BoundedRead.text(folder.appendingPathComponent("go.mod"))?.firstMatch(of: #/(?m)^module\s+"?([^\s"]+)/#).map { String($0.1) }
	}

	private static func exists(_ folder: URL) -> Bool {
		FileManager.default.fileExists(atPath: folder.appendingPathComponent("go.mod").path)
	}
}
