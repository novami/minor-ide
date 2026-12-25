import AppKit

/// The icon of a file by its name: an SF Symbol tinted by the kind of file. It does not
/// depend on the applications installed on the Mac, unlike the icons of the Finder.
enum FileIcon {
	struct Look: Equatable {
		let symbol: String
		let color: NSColor
	}

	/// One image for each symbol, not for each row that shows it.
	private static var images: [String: NSImage] = [:]

	private static func image(_ symbol: String) -> NSImage {
		if let known = images[symbol] { return known }
		let image = NSImage.symbol(symbol, nil)
		images[symbol] = image
		return image
	}

	/// Shows the icon of a file or folder. The tint stays readable in a selected row.
	static func show(_ name: String, isDirectory: Bool = false, in view: NSImageView, pointSize: CGFloat = 13) {
		let look = look(of: name, isDirectory: isDirectory)
		view.image = image(look.symbol)
		view.symbolConfiguration = .init(pointSize: pointSize, weight: .medium)
		view.contentTintColor = look.color
	}

	static func look(of name: String, isDirectory: Bool = false) -> Look {
		if isDirectory { return Look(symbol: "folder.fill", color: .controlAccentColor) }
		let name = (name as NSString).lastPathComponent.lowercased()
		switch name {
		case "go.mod", "go.sum": return Look(symbol: "shippingbox", color: .systemCyan)
		case "dockerfile": return Look(symbol: "shippingbox", color: .systemBlue)
		case "makefile": return Look(symbol: "hammer", color: .systemGray)
		case ".gitignore", ".gitattributes", ".dockerignore": return Look(symbol: "eye.slash", color: .systemGray)
		default: break
		}
		if name == ".env" || name.hasPrefix(".env.") { return Look(symbol: "key", color: .systemYellow) }
		let code = "chevron.left.forwardslash.chevron.right"
		return switch (name as NSString).pathExtension {
		case "php": Look(symbol: code, color: .systemIndigo)
		case "phpt": Look(symbol: "checkmark.diamond", color: .systemIndigo)
		case "latte": Look(symbol: "curlybraces", color: .systemOrange)
		case "neon", "yml", "yaml", "toml", "ini": Look(symbol: "gearshape", color: .systemTeal)
		case "go": Look(symbol: code, color: .systemCyan)
		case "js", "jsx", "mjs", "cjs": Look(symbol: "curlybraces", color: .systemYellow)
		case "ts", "tsx": Look(symbol: "curlybraces", color: .systemBlue)
		case "vue": Look(symbol: code, color: .systemGreen)
		case "json": Look(symbol: "curlybraces", color: .systemGreen)
		case "css": Look(symbol: "number", color: .systemPurple)
		case "scss", "sass", "less": Look(symbol: "number", color: .systemPink)
		case "html", "htm": Look(symbol: code, color: .systemRed)
		case "xml": Look(symbol: code, color: .systemGray)
		case "md": Look(symbol: "doc.richtext", color: .systemBlue)
		case "sql": Look(symbol: "cylinder.split.1x2", color: .systemBrown)
		case "sh", "bash", "zsh": Look(symbol: "terminal", color: .systemGreen)
		case "txt", "log": Look(symbol: "doc.text", color: .systemGray)
		case "png", "jpg", "jpeg", "gif", "webp", "svg", "ico": Look(symbol: "photo", color: .systemMint)
		case "lock": Look(symbol: "lock", color: .systemGray)
		default: Look(symbol: "doc", color: .secondaryLabelColor)
		}
	}
}
