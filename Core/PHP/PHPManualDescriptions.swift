import Foundation

/// Lines `page<tab>description` sorted by the bytes of the page. They stay in the file, a search reads only a few.
nonisolated struct PHPManualDescriptions: Sendable {
	private let data: Data

	init(_ data: Data) { self.data = data }

	subscript(page: String) -> String? {
		data.withUnsafeBytes { bytes in
			let page = Array(page.utf8)
			var low = 0, high = bytes.count
			while low < high {
				// The line around the middle.
				var start = (low + high) / 2
				while start > low, bytes[start - 1] != 0x0A { start -= 1 }
				var end = start
				while end < high, bytes[end] != 0x0A { end += 1 }
				let line = bytes[start..<end]
				guard let tab = line.firstIndex(of: 0x09) else { return nil }
				let name = line[..<tab]
				if name.elementsEqual(page) { return String(decoding: line[(tab + 1)...], as: UTF8.self) }
				if name.lexicographicallyPrecedes(page) { low = min(end + 1, high) } else { high = start }
			}
			return nil
		}
	}
}
