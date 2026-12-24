import Foundation
@testable import MinorIDE

extension GitTool {
	/// Git itself. `/usr/bin/git` only looks it up in the developer tools, again for every command.
	static let testPath: String = {
		let found = ToolProcess.run("/usr/bin/xcrun", ["-f", "git"], environment: [:], timeout: 20)
		let path = String(decoding: found?.stdout ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
		return FileManager.default.isExecutableFile(atPath: path) ? path : "/usr/bin/git"
	}()
}
