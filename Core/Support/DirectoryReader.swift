import Foundation

/// The entries of one folder, as every walk of a project sees them: what is never read is
/// left out, a link to a file counts as a file and links to folders are not followed
/// (cycles). Types come from `readdir`, without a `stat` per file.
nonisolated enum DirectoryReader {
	struct Entry {
		let name: String
		let isFolder: Bool
	}

	/// Empty when the folder cannot be read.
	static func entries(_ path: String) -> [Entry] {
		guard let dir = opendir(path) else { return [] }
		defer { closedir(dir) }
		var result: [Entry] = []
		while let entry = readdir(dir) {
			let name = withUnsafePointer(to: entry.pointee.d_name) {
				$0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
			}
			if name == "." || name == ".." || ExclusionPolicy.neverRead(name) { continue }
			var type = Int32(entry.pointee.d_type)
			if type == DT_LNK || type == DT_UNKNOWN {
				var info = stat()
				guard stat(path + "/" + name, &info) == 0 else { continue }
				let isFolder = info.st_mode & S_IFMT == S_IFDIR
				if type == DT_LNK, isFolder { continue }
				type = isFolder ? DT_DIR : info.st_mode & S_IFMT == S_IFREG ? DT_REG : DT_UNKNOWN
			}
			if type == DT_DIR || type == DT_REG { result.append(Entry(name: name, isFolder: type == DT_DIR)) }
		}
		return result
	}
}
