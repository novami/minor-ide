import AppKit
import CryptoKit

/// Which page is debugged in which browser. Kept in the app's preferences for every project, nothing is written into it.
nonisolated public struct BrowserTarget: Equatable, Sendable {
	public struct Browser: Equatable, Sendable {
		public let id: String
		public let name: String
		/// The program inside of the application.
		public let program: URL
	}

	private static let key = "DebugBrowsers"
	/// Those that let others debug them.
	private static let known = ["com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "com.vivaldi.Vivaldi", "org.chromium.Chromium", "com.google.Chrome.canary"]

	public var address: String
	public var browser: String

	public static func browsers() -> [Browser] {
		known.compactMap { id in
			guard let place = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id), let program = Bundle(url: place)?.executableURL else { return nil }
			return Browser(id: id, name: place.deletingPathExtension().lastPathComponent, program: program)
		}
	}

	/// What the project used last, or where its development server probably is.
	public static func last(for project: URL, defaults: UserDefaults = .standard) -> BrowserTarget {
		let stored = (defaults.dictionary(forKey: key)?[project.standardizedFileURL.path] as? [String: String]) ?? [:]
		return BrowserTarget(address: stored["address"] ?? guess(for: project), browser: stored["browser"] ?? "")
	}

	public func save(for project: URL, defaults: UserDefaults = .standard) {
		var all = defaults.dictionary(forKey: Self.key) ?? [:]
		// An address with a password lasts only this time.
		let isPrivate = DebugArguments.masked([address]) != [address]
		all[project.standardizedFileURL.path] = isPrivate ? ["browser": browser] : ["address": address, "browser": browser]
		defaults.set(all, forKey: Self.key)
	}

	static func guess(for project: URL) -> String {
		guard let package = NodePackage.all(with: "vite", in: project).first else { return "http://localhost/" }
		let settings = ["ts", "mts", "js", "mjs"].lazy.compactMap { BoundedRead.text(package.folder.appendingPathComponent("vite.config." + $0)) }.first
		let port = settings?.firstMatch(of: #/\bport:\s*(\d{2,5})\b/#).map { String($0.1) } ?? "5173"
		return "http://localhost:\(port)/"
	}

	/// The address as a browser takes it, nil when it is not one of a page.
	public static func page(_ text: String) -> String? {
		let text = text.trimmingCharacters(in: .whitespaces), full = text.contains("://") || text.isEmpty ? text : "http://" + text
		guard let url = URL(string: full), ["http", "https"].contains(url.scheme?.lowercased()), url.host()?.isEmpty == false else { return nil }
		return url.absoluteString
	}

	/// The browser keeps its cookies here, apart from those of the user and of other projects.
	public static func profile(for project: URL, browser: String) -> URL {
		let name = SHA256.hash(data: Data((browser + "\n" + project.standardizedFileURL.path).utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
		return AppData.folder.appendingPathComponent("DebugBrowsers/" + name)
	}
}
