import Foundation

/// Token colours as JSON: {"name": …, "colors": {"keyword": "#RRGGBB", …}}. Kinds without a
/// colour use the text colour.
nonisolated public struct Theme: Sendable, Codable, Equatable {
	public var name: String
	public var colors: [String: String]

	public init(json: String) throws {
		self = try JSONDecoder().decode(Theme.self, from: Data(json.utf8))
	}

	/// RGBA components (0…1) of a kind's colour, nil for the text colour.
	public func rgba(_ kind: TokenKind) -> (Double, Double, Double, Double)? {
		guard let hex = colors[kind.name], hex.hasPrefix("#") else { return nil }
		let digits = hex.dropFirst()
		guard digits.count == 6 || digits.count == 8, let value = UInt64(digits, radix: 16) else { return nil }
		let v = digits.count == 6 ? value << 8 | 0xFF : value
		return (Double(v >> 24 & 0xFF) / 255, Double(v >> 16 & 0xFF) / 255, Double(v >> 8 & 0xFF) / 255, Double(v & 0xFF) / 255)
	}

	/// The kind's colour moved towards black or white (away from the background) until it
	/// has at least `ratio` WCAG contrast against `background`. For Increase Contrast.
	public func rgba(_ kind: TokenKind, contrast ratio: Double, against background: (Double, Double, Double)) -> (Double, Double, Double, Double)? {
		guard let c = rgba(kind) else { return nil }
		let bg = Self.luminance(background)
		let target = bg > 0.18 ? 0.0 : 1.0
		var t = 0.0, color = c
		while Self.contrast(Self.luminance((color.0, color.1, color.2)), bg) < ratio, t < 1 {
			t = min(1, t + 0.05)
			color = (c.0 + (target - c.0) * t, c.1 + (target - c.1) * t, c.2 + (target - c.2) * t, c.3)
		}
		return color
	}

	/// WCAG relative luminance of an sRGB colour.
	public static func luminance(_ c: (Double, Double, Double)) -> Double {
		func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
		return 0.2126 * linear(c.0) + 0.7152 * linear(c.1) + 0.0722 * linear(c.2)
	}

	public static func contrast(_ a: Double, _ b: Double) -> Double {
		(max(a, b) + 0.05) / (min(a, b) + 0.05)
	}
}

/// The colours of code the user chooses (settings.json "color_theme"), each for the light and the dark appearance.
nonisolated public enum CodeColors: String, Sendable, CaseIterable {
	/// Few colours: names of types, variables and properties keep the colour of the text.
	case muted
	case vivid
	case blueSand = "blue_sand"

	public func theme(dark: Bool) -> Theme {
		switch self {
		case .muted: dark ? Self.mutedDark : Self.mutedLight
		case .vivid: dark ? Self.vividDark : Self.vividLight
		case .blueSand: dark ? Self.blueSandDark : Self.blueSandLight
		}
	}

	// Constants, valid JSON checked by the tests: a failure is a programming error.
	// swiftlint:disable force_try
	private static let mutedLight = try! Theme(json: """
		{"name": "Muted Light", "colors": {
			"keyword": "#3F4FC0", "function": "#8A5A00", "string": "#9C4326", "escape": "#9C4326",
			"number": "#6B4FA0", "constant": "#6B4FA0", "comment": "#68737E", "tag": "#3F4FC0",
			"attribute": "#8A5A00", "macro": "#6B4FA0", "invalid": "#D32F2F"}}
		""")
	private static let mutedDark = try! Theme(json: """
		{"name": "Muted Dark", "colors": {
			"keyword": "#AAB6FF", "function": "#F0C987", "string": "#D9A08C", "escape": "#E8C0A8",
			"number": "#C5B3E6", "constant": "#C5B3E6", "comment": "#8792A0", "tag": "#AAB6FF",
			"attribute": "#F0C987", "macro": "#C5B3E6", "invalid": "#FF6B6B"}}
		""")
	private static let vividLight = try! Theme(json: """
		{"name": "Vivid Light", "colors": {
			"keyword": "#B3126B", "type": "#6F2DBD", "function": "#0063B8", "string": "#B33A00",
			"escape": "#8F3A00", "number": "#7D5A00", "constant": "#7D5A00", "comment": "#667387",
			"property": "#3B55A5", "tag": "#B3126B", "attribute": "#6F2DBD", "macro": "#B33A00",
			"invalid": "#D32F2F"}}
		""")
	private static let vividDark = try! Theme(json: """
		{"name": "Vivid Dark", "colors": {
			"keyword": "#FF7AB2", "type": "#D0A8FF", "function": "#5DB8FF", "string": "#FFA072",
			"escape": "#FFD0A8", "number": "#FFD866", "constant": "#FFD866", "comment": "#8492A6",
			"property": "#B3C7FF", "tag": "#FF7AB2", "attribute": "#D0A8FF", "macro": "#FFA072",
			"invalid": "#FF6B6B"}}
		""")
	private static let blueSandLight = try! Theme(json: """
		{"name": "Blue and Sand Light", "colors": {
			"keyword": "#0B57D0", "type": "#9A4A00", "function": "#7A5B00", "string": "#A8321C",
			"escape": "#B84A00", "number": "#6B3FA0", "constant": "#6B3FA0", "comment": "#6A7682",
			"variable": "#1F4E79", "property": "#46525F", "tag": "#0B57D0", "attribute": "#9A4A00",
			"macro": "#AD1457", "invalid": "#D32F2F"}}
		""")
	private static let blueSandDark = try! Theme(json: """
		{"name": "Blue and Sand Dark", "colors": {
			"keyword": "#6CB2F7", "type": "#F0B67F", "function": "#F3DC9B", "string": "#E59A86",
			"escape": "#FFC9A3", "number": "#CDB4F6", "constant": "#CDB4F6", "comment": "#8593A3",
			"variable": "#B7D3F2", "property": "#CBD3DD", "tag": "#6CB2F7", "attribute": "#F0B67F",
			"macro": "#F48FB1", "invalid": "#FF6B6B"}}
		""")
	// swiftlint:enable force_try
}
