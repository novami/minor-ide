import AppKit
import WebKit

/// View › Markdown Preview: the text of a Markdown document as a page beside it, renewed as it is
/// written. Scripts are off and the page cannot load anything, images come from the document's folder.
@MainActor
final class MarkdownPreview: NSObject, NSWindowDelegate, WKNavigationDelegate {
	private static var open: [ObjectIdentifier: MarkdownPreview] = [:]
	private nonisolated static let maxImage = 8 << 20
	/// Of one page, which may show the same picture many times.
	private nonisolated static let maxImages = 64 << 20

	let window: NSWindow
	let web: WKWebView
	private weak var document: FileDocument?
	private let id: ObjectIdentifier
	private var observer: (any NSObjectProtocol)?
	private var update: Task<Void, Never>?
	private var scroll: CGFloat = 0
	private var shown = ""

	static func show(_ document: FileDocument, beside owner: NSWindow) {
		let id = ObjectIdentifier(document)
		let preview = open[id] ?? MarkdownPreview(document, id: id, beside: owner)
		open[id] = preview
		preview.window.makeKeyAndOrderFront(nil)
	}

	static func preview(of document: FileDocument) -> MarkdownPreview? { open[ObjectIdentifier(document)] }

	private init(_ document: FileDocument, id: ObjectIdentifier, beside owner: NSWindow) {
		self.document = document
		self.id = id
		let configuration = WKWebViewConfiguration()
		configuration.defaultWebpagePreferences.allowsContentJavaScript = false
		configuration.websiteDataStore = .nonPersistent()
		web = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 800), configuration: configuration)
		window = NSWindow(contentRect: web.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
		super.init()
		web.navigationDelegate = self
		web.setAccessibilityLabel(Strings.menu.markdownPreview)
		window.contentView = web
		window.isReleasedWhenClosed = false
		window.tabbingMode = .disallowed
		window.delegate = self
		// Next to the editor when the screen has room there.
		let frame = owner.frame, screen = owner.screen?.visibleFrame ?? frame
		let x = frame.maxX + window.frame.width <= screen.maxX ? frame.maxX : max(screen.minX, screen.maxX - window.frame.width)
		window.setFrame(NSRect(x: x, y: max(screen.minY, frame.maxY - min(frame.height, screen.height)), width: window.frame.width,
		                       height: min(frame.height, screen.height)), display: false)
		observer = NotificationCenter.default.addObserver(forName: FileDocument.textDidChange, object: document, queue: .main) { [weak self] _ in
			MainActor.assumeIsolated { self?.schedule(after: .milliseconds(300)) }
		}
		schedule(after: .zero)
	}

	private func schedule(after delay: Duration) {
		update?.cancel()
		update = Task { [weak self] in
			if delay > .zero { try? await Task.sleep(for: delay) }
			guard !Task.isCancelled, let self, let document else { return }
			let name = document.url?.lastPathComponent ?? Strings.menu.markdownPreview
			window.title = name
			window.subtitle = Strings.menu.markdownPreview
			let text = document.text.rope.string, folder = document.url?.deletingLastPathComponent()
			let page = await Task.detached(priority: .userInitiated) {
				var left = Self.maxImages
				return MarkdownHTML.page(MarkdownHTML.body(text) { path in
					guard left > 0, let source = folder.flatMap({ Self.image(path, in: $0) }) else { return nil }
					left -= source.utf8.count
					return source
				}, title: name)
			}.value
			guard !Task.isCancelled, page != shown else { return }
			let position = try? await web.evaluateJavaScript("window.scrollY") as? CGFloat
			scroll = position ?? scroll
			shown = page
			web.loadHTMLString(page, baseURL: nil)
		}
	}

	/// A picture below the folder of the document.
	private nonisolated static func image(_ path: String, in folder: URL) -> String? {
		guard !path.contains(":"), !path.hasPrefix("/"), let plain = path.split(separator: "?").first.flatMap({ String($0).removingPercentEncoding }) else { return nil }
		let types = ["png": "png", "jpg": "jpeg", "jpeg": "jpeg", "gif": "gif", "webp": "webp", "svg": "svg+xml"]
		let url = folder.appendingPathComponent(plain).resolvingSymlinksInPath()
		let base = folder.resolvingSymlinksInPath().path + "/"
		guard url.path.hasPrefix(base), let type = types[url.pathExtension.lowercased()], let data = BoundedRead.data(url, limit: maxImage) else { return nil }
		return "data:image/\(type);base64," + data.base64EncodedString()
	}

	func webView(_ webView: WKWebView, didFinish navigation: WKNavigation?) {
		webView.evaluateJavaScript("window.scrollTo(0, \(scroll))")
	}

	/// The page itself and places in it. Links of the web open in the browser.
	func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
		guard let url = action.request.url else { return .cancel }
		if url.scheme == "about" { return .allow }
		if action.navigationType == .linkActivated, ["http", "https", "mailto"].contains(url.scheme?.lowercased()) { NSWorkspace.shared.open(url) }
		return .cancel
	}

	func windowWillClose(_ notification: Notification) {
		update?.cancel()
		if let observer { NotificationCenter.default.removeObserver(observer) }
		Self.open[id] = nil
	}
}
