import AppKit
import MinorUpdater
import SwiftUI

/// MinorIDE › Settings… (⌘,): tabs in the toolbar (HIG), changes saved to the user's
/// settings.json at once and applied to open files through its file watcher.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
	static let shared = SettingsWindow()
	let store = SettingsStore()
	private var window: NSWindow?

	func show() {
		store.load()
		if ToolsModel.shared.checks.isEmpty { ToolsModel.shared.refresh() }
		if window == nil { window = makeWindow() }
		window?.makeKeyAndOrderFront(nil)
		store.measureHistory()
	}

	private func makeWindow() -> NSWindow {
		let tabs = SettingsTabs()
		tabs.tabStyle = .toolbar
		func add(_ view: some View, _ title: String, _ symbol: String) {
			let host = NSHostingController(rootView: view.onGeometryChange(for: CGFloat.self, of: \.size.height) { [weak tabs] in tabs?.fit($0, of: title) })
			host.sizingOptions = .preferredContentSize // the window takes each tab's size
			let item = NSTabViewItem(viewController: host)
			item.label = title
			item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
			tabs.addTabViewItem(item)
		}
		add(GeneralSettingsView(store: store), Strings.settings.general, "gearshape")
		add(FormatSettingsView(store: store), Strings.settings.formatting, "text.alignleft")
		add(ToolsSettingsView(model: ToolsModel.shared), Strings.settings.tools, "hammer")
		add(UpdatesSettingsView(), Strings.updates.title, "arrow.triangle.2.circlepath")
		tabs.title = tabs.tabViewItems.first?.label
		let window = NSWindow(contentViewController: tabs) // its title follows tabs.title
		window.styleMask = [.titled, .closable]
		window.toolbarStyle = .preference
		window.isReleasedWhenClosed = false
		window.delegate = self
		window.center()
		return window
	}

#if DEBUG
	/// Saves one tab of the window (snapshot runs) and prints its size.
	func snapshot(tab: Int, to path: String) {
		show()
		(window?.contentViewController as? NSTabViewController)?.selectedTabViewItemIndex = tab
		let deadline = Date().addingTimeInterval(tab == 2 ? 8 : 1) // SwiftUI layout. Tool checks run in the background
		while Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
		guard let window, let content = window.contentView else { return }
		window.displayIfNeeded()
		print(window.title, NSStringFromSize(content.bounds.size))
		if let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) {
			content.drawPicture(in: content.bounds, to: rep)
			try? rep.pngOnWindowBackground?.write(to: URL(fileURLWithPath: path))
		}
	}
#endif

	/// The file may have been edited by hand meanwhile.
	func windowDidBecomeKey(_ notification: Notification) {
		store.load()
		store.measureHistory()
	}
}

/// The window title follows the selected tab (HIG), its height what the tab shows.
final class SettingsTabs: NSTabViewController {
	override func tabView(_ tabView: NSTabView, didSelect item: NSTabViewItem?) {
		super.tabView(tabView, didSelect: item)
		if let item { title = item.label }
	}

	/// The system fits the window only when a tab is chosen, but its content may grow later, as with a warning.
	func fit(_ height: CGFloat, of title: String) {
		guard tabViewItems.indices.contains(selectedTabViewItemIndex), tabViewItems[selectedTabViewItemIndex].label == title,
		      let shown = tabViewItems[selectedTabViewItemIndex].viewController?.view, let window = shown.window else { return }
		let more = height - shown.frame.height
		guard abs(more) >= 1 else { return }
		var frame = window.frame
		frame.size.height += more
		frame.origin.y -= more // the title stays where it is
		window.setFrame(frame, display: true)
	}
}

/// The user's settings.json as the Settings window shows and changes it.
@MainActor @Observable
final class SettingsStore {
	private(set) var file = SettingsFile()
	/// settings.json is not valid JSON: the window does not overwrite it.
	private(set) var unreadable = false
	/// Section shown in Formatting: "*" or a language id. (A store property, not @State:
	/// SwiftUI's macros are not available with the Command Line Tools.)
	var section = "*"
	/// Bytes Local History takes now, nil until they are counted.
	private(set) var historySize: Int?
	private var isMeasuring = false
	private let url: URL

	init(url: URL = SettingsFile.userURL) { self.url = url }

	func load() {
		guard let data = try? Data(contentsOf: url) else {
			file = SettingsFile()
			unreadable = false
			return
		}
		if let parsed = try? SettingsFile(json: data) {
			file = parsed
			unreadable = false
		} else {
			unreadable = true
		}
	}

	func measureHistory() {
		guard !isMeasuring else { return }
		isMeasuring = true
		Task {
			historySize = await Task.detached(priority: .userInitiated) { LocalHistory().size() }.value
			isMeasuring = false
		}
	}

	/// A format property of `section` ("*" or a language id) as written in the file.
	func value(_ section: String, _ key: String) -> String? { file.format[section]?[key] }

	/// `section` nil sets a top-level key, nil `value` removes the key (back to the default).
	func set(_ section: String?, _ key: String, _ value: JSONValue?) {
		do {
			try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
			let data = try SettingsFile.updating(try? Data(contentsOf: url), section: section, key: key, value: value)
			try data.write(to: url, options: .atomic)
			load()
		} catch {
			unreadable = true
		}
	}
}

struct GeneralSettingsView: View {
	let store: SettingsStore
	private static let installedFamilies = EditorView.monospacedFamilies

	/// Installed monospaced families, plus one written by hand in settings.json.
	private var families: [String] {
		guard let f = store.file.fontFamily, !Self.installedFamilies.contains(f) else { return Self.installedFamilies }
		return Self.installedFamilies + [f]
	}

	/// Sizes offered, plus one written by hand in settings.json.
	private var sizes: [Int] {
		let set = Set([9, 10, 11, 12, 13, 14, 15, 16, 18, 20, 22, 24] + [store.file.fontSize.map { Int($0) }].compactMap { $0 })
		return set.sorted()
	}

	/// Megabytes offered for Local History, plus a number written by hand in settings.json.
	private var historyLimits: [Int] {
		Set([100, 250, 500, 1024, 2048, 5120, 10_240] + [store.file.localHistoryLimit].compactMap(\.self)).sorted()
	}

	/// `1 GB`, in the language of the application.
	private static func size(_ bytes: Int) -> String {
		Int64(bytes).formatted(.byteCount(style: .memory).locale(L10n.current.locale))
	}

	private static func name(_ colors: CodeColors) -> String {
		switch colors {
		case .muted: Strings.settings.colorsMuted
		case .vivid: Strings.settings.colorsVivid
		case .blueSand: Strings.settings.colorsBlueSand
		}
	}

	/// Open editors change at once. The file watcher would follow a moment later.
	private func applyToEditors() {
		AppDelegate.loadEditorSettings()
	}

	@AppStorage(AppDelegate.reopenKey) private var reopensLastProject = true

	var body: some View {
		Form {
			Section {
				Toggle(Strings.settings.reopenLastProject, isOn: $reopensLastProject)
				Text(Strings.settings.reopenLastProjectInfo)
					.font(.callout).foregroundStyle(.secondary)
			}
			Section {
				Picker(Strings.settings.language, selection: Binding(
					get: { AppLanguage.preference(store.file) ?? "" },
					set: { code in
						store.set(nil, "language", code.isEmpty ? nil : .string(code))
						AppLanguage.changed(to: code.isEmpty ? nil : code, in: NSApp.keyWindow)
					})) {
					Text(Strings.settings.systemDefault).tag("")
					Divider()
					ForEach(AppLanguage.choices, id: \.code) { Text($0.name).tag($0.code) }
				}
				Text(Strings.settings.languageInfo)
					.font(.callout).foregroundStyle(.secondary)
			}
			.disabled(store.unreadable)
			Section {
				Picker(Strings.settings.codeColors, selection: Binding(
					get: { store.file.colorTheme.flatMap(CodeColors.init(rawValue:)) ?? .muted },
					set: { store.set(nil, "color_theme", $0 == .muted ? nil : .string($0.rawValue)); applyToEditors() })) {
					ForEach(CodeColors.allCases, id: \.self) { Text(Self.name($0)).tag($0) }
				}
				Picker(Strings.settings.font, selection: Binding(
					get: { store.file.fontFamily ?? "" },
					set: { store.set(nil, "font_family", $0.isEmpty ? nil : .string($0)); applyToEditors() })) {
					Text(Strings.settings.automatic).tag("")
					Divider()
					ForEach(families, id: \.self) { Text($0).tag($0) }
				}
				Picker(Strings.settings.size, selection: Binding(
					get: { Int(store.file.fontSize ?? Double(EditorView.defaultFontSize)) },
					set: { store.set(nil, "font_size", $0 == Int(EditorView.defaultFontSize) ? nil : .number(Double($0))); applyToEditors() })) {
					ForEach(sizes, id: \.self) { Text("\($0)").tag($0) }
				}
				Text(Strings.settings.automaticFontInfo)
					.font(.callout).foregroundStyle(.secondary)
			}
			.disabled(store.unreadable)
			Section {
				Toggle(Strings.settings.saveFilesAutomatically, isOn: Binding(
					get: { store.file.autoSave ?? false },
					set: { store.set(nil, "auto_save", .bool($0)) }))
				Text(Strings.settings.autosaveInfo)
					.font(.callout).foregroundStyle(.secondary)
			}
			.disabled(store.unreadable)
			Section {
				Picker(Strings.settings.historyLimit, selection: Binding(
					get: { store.file.localHistoryLimit ?? LocalHistory.defaultLimit },
					set: { store.set(nil, "local_history_limit", $0 == LocalHistory.defaultLimit ? nil : .number(Double($0))) })) {
					ForEach(historyLimits, id: \.self) { Text(Self.size($0 << 20)).tag($0) }
				}
				LabeledContent(Strings.settings.historySize, value: store.historySize.map(Self.size) ?? "…")
				Text(Strings.settings.historyLimitInfo)
					.font(.callout).foregroundStyle(.secondary)
			}
			.disabled(store.unreadable)
			SettingsFileSection(store: store)
		}
		.formStyle(.grouped)
		.frame(width: 520)
		.fixedSize(horizontal: false, vertical: true)
	}
}

/// The Updates tab, the same in every Minor app.
struct UpdatesSettingsView: View {
	var body: some View {
		Form {
			UpdatesSection(updater: AppUpdates.updater, labels: .init(
				title: Strings.updates.title,
				automatic: Strings.updates.automatic,
				currentVersion: Strings.updates.currentVersion,
				lastCheck: Strings.updates.lastCheck,
				checkFailed: Strings.updates.checkFailed,
				never: Strings.updates.never,
				checkNow: Strings.updates.checkNow,
				available: { Strings.updates.available(version: $0) },
				readOnlyLocation: Strings.updates.readOnlyLocation,
				ready: { Strings.updates.ready(version: $0) },
				downloading: Strings.updates.downloading,
				installing: Strings.updates.installing,
				restartNeeded: Strings.updates.restartNeeded,
				translocated: Strings.updates.translocated,
				removeQuarantine: Strings.updates.removeQuarantine,
				reason: { $0 == "Updates are disabled for unsigned builds" ? Strings.updates.unsignedBuild : $0 }
			))
		}
		.formStyle(.grouped)
	}
}

/// Where the settings live, and a warning when the file cannot be read.
struct SettingsFileSection: View {
	let store: SettingsStore

	var body: some View {
		Section {
			if store.unreadable {
				Label(Strings.settings.invalidSettingsFile,
				      systemImage: "exclamationmark.triangle.fill")
					.foregroundStyle(.orange)
			}
			HStack {
				Text(Strings.settings.settingsFileInfo)
					.font(.callout).foregroundStyle(.secondary)
				Spacer()
				Button(Strings.settings.openSettingsJson) { NSApp.sendAction(#selector(AppDelegate.openUserSettings(_:)), to: nil, from: nil) }
			}
		}
	}
}

struct FormatSettingsView: View {
	let store: SettingsStore
	private var section: String { store.section }

	/// Language ids of settings.json with their names.
	static let languages: [(String, String)] = [
		("php", "PHP"), ("go", "Go"), ("latte", "Latte"), ("neon", "NEON"), ("sql", "SQL"),
		("javascript", "JavaScript"), ("typescript", "TypeScript"), ("vue", "Vue"), ("json", "JSON"),
		("html", "HTML"), ("css", "CSS"), ("scss", "SCSS"), ("xml", "XML"), ("yaml", "YAML"),
		("markdown", "Markdown"), ("shell", "Shell"), ("makefile", "Makefile"), ("dockerfile", "Dockerfile"),
		("dotenv", ".env"), ("batch", "Batch"),
	]

	var body: some View {
		Form {
			Section {
				Picker(Strings.settings.language, selection: Binding(get: { store.section }, set: { store.section = $0 })) {
					Text(Strings.settings.allLanguages).tag("*")
					Divider()
					ForEach(Self.languages, id: \.0) { Text($0.1).tag($0.0) }
					Divider()
					Text(Strings.format.plainText).tag("text")
				}
			} footer: {
				Text(section == "*"
					? Strings.settings.allLanguagesInfo
					: Strings.settings.languageOverrideInfo)
			}
			.disabled(store.unreadable)
			Section {
				if section == "php" {
					row(Strings.settings.codingStandard, "preset", [("psr12", "PSR-12"), ("nette", "Nette")])
				}
				row(Strings.settings.indentWith, "indent_style", [("tab", Strings.format.tabs), ("space", Strings.settings.spaces)])
				row(Strings.settings.indentSize, "indent_size", numbers(1...8), number: true)
			} footer: {
				// Paragraphs of their own, the lines break by the width.
				VStack(alignment: .leading, spacing: 6) {
					Text(Strings.settings.codingStandardInfo)
					Text(Strings.settings.formatPrecedenceInfo)
				}
			}
			.disabled(store.unreadable) // the file section stays usable: it opens the file to fix
			Section {
				row(Strings.settings.formatOnSave, "format_on_save", [("true", Strings.settings.formatTheFile), ("false", Strings.settings.dontFormat)])
			} footer: {
				Text(Strings.settings.formatOnSaveInfo)
			}
			.disabled(store.unreadable)
			SettingsFileSection(store: store)
		}
		.formStyle(.grouped)
		.frame(width: 520)
		.fixedSize(horizontal: false, vertical: true)
	}

	private func numbers(_ range: ClosedRange<Int>) -> [(String, String)] { range.map { ("\($0)", "\($0)") } }

	/// A picker over one property: Default (key absent) or one of `options`, a value written
	/// by hand that is not among them is shown too.
	private func row(_ title: String, _ key: String, _ options: [(String, String)], number: Bool = false) -> some View {
		let current = store.value(section, key)
		var choices = options
		if let current, !choices.contains(where: { $0.0 == current }) { choices.append((current, current)) }
		return Picker(title, selection: Binding(
			get: { current ?? "" },
			set: { raw in store.set(section, key, raw.isEmpty ? nil : Self.json(raw, key: key)) })) {
			Text(Strings.settings.default).tag("")
			Divider()
			ForEach(choices, id: \.0) { Text($0.1).tag($0.0) }
		}
	}

	/// Numbers and booleans are written as JSON numbers and booleans, like the template.
	private static func json(_ raw: String, key: String) -> JSONValue {
		if raw == "true" || raw == "false" { return .bool(raw == "true") }
		if let n = Double(raw), ["indent_size", "tab_width", "max_line_length"].contains(key) { return .number(n) }
		return .string(raw)
	}
}
