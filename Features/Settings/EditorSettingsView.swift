import SwiftUI

/// How code looks in every editor and when it is saved.
struct EditorSettingsView: View {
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

	/// Open editors change at once. The file watcher would follow a moment later.
	private func applyToEditors() {
		AppDelegate.loadEditorSettings()
	}

	var body: some View {
		Form {
			Section {
				CodeColorsChoice(selected: store.file.colorTheme.flatMap(CodeColors.init(rawValue:)) ?? .muted) {
					store.set(nil, "color_theme", $0 == .muted ? nil : .string($0.rawValue))
					applyToEditors()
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
			SettingsFileSection(store: store)
		}
		.formStyle(.grouped)
		.frame(width: 520)
		.fixedSize(horizontal: false, vertical: true)
	}
}
