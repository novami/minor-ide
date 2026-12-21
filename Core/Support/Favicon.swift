import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The icon of the server behind a Git remote, from `https://host/favicon.ico`.
nonisolated public enum Favicon {
	private static let limit = 256 * 1024

	/// The address of the icon of an https, ssh or scp-like Git address, nil for a host without
	/// a dot (an alias of the SSH configuration or a machine of the local network).
	public static func url(for address: String) -> URL? {
		var host: String?, port: Int?
		if address.contains("://") {
			guard let parts = URLComponents(string: address) else { return nil }
			host = parts.host
			// The port of an SSH address says nothing about the web server.
			if parts.scheme?.lowercased() == "https" { port = parts.port }
		} else if let colon = address.firstIndex(of: ":") {
			host = address[..<colon].split(separator: "@").last.map(String.init)
		}
		guard let host, host.contains("."), !host.contains("/") else { return nil }
		var icon = URLComponents()
		icon.scheme = "https"
		icon.host = host
		icon.port = port
		icon.path = "/favicon.ico"
		return icon.url
	}

	/// Sends no cookies and keeps nothing on disk. nil for anything but a small bitmap image.
	public static func load(_ url: URL) async -> CGImage? {
		let configuration = URLSessionConfiguration.ephemeral
		configuration.httpShouldSetCookies = false
		configuration.timeoutIntervalForResource = 8
		let session = URLSession(configuration: configuration)
		defer { session.finishTasksAndInvalidate() }
		guard let (bytes, response) = try? await session.bytes(from: url),
		      (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
		var data = Data()
		do {
			for try await byte in bytes {
				data.append(byte)
				if data.count > limit { return nil }
			}
		} catch {
			return nil
		}
		return image(data)
	}

	/// The largest picture of the file, scaled down to 64 pixels.
	public static func image(_ data: Data) -> CGImage? {
		guard let source = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(source),
		      [UTType.ico, .png, .jpeg, .gif].contains(where: { $0.identifier == type as String }) else { return nil }
		func width(_ index: Int) -> Int {
			let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
			return properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
		}
		guard let best = (0..<min(CGImageSourceGetCount(source), 16)).max(by: { width($0) < width($1) }),
		      width(best) > 0, width(best) <= 1024 else { return nil }
		let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 64] as CFDictionary
		return CGImageSourceCreateThumbnailAtIndex(source, best, options)
	}
}
