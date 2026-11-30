import AppKit
import SwiftUI

/// File › Toolchains…: which installed PHP and Go the project's tools use.
struct ToolchainsView: View {
	nonisolated struct Installation: Identifiable, Sendable {
		let path: String
		let version: String?
		var id: String { path }
		var title: String { version.map { $0 + " — " + path } ?? path }
	}

	let project: Project
	let close: () -> Void

	@State private var selection: [Toolchain: String]
	@State private var found: [Toolchain: [Installation]]?
	@State private var failure: String?

	init(project: Project, close: @escaping () -> Void) {
		self.project = project
		self.close = close
		_selection = State(initialValue: Toolchains.selection(project: project.url))
	}

	var body: some View {
		VStack(spacing: 0) {
			Form {
				Section {
					picker("PHP", .php)
					picker("Go", .go)
				} header: {
					Text(Strings.toolchains.title)
				} footer: {
					VStack(alignment: .leading, spacing: 6) {
						Text(failure ?? Strings.toolchains.info)
						if found?[.php]?.isEmpty == true { Text(Strings.tools.optionalForPHP).textSelection(.enabled) }
					}
				}
			}
			.formStyle(.grouped)
			HStack {
				if found == nil { ProgressView().controlSize(.small) }
				Spacer()
				Button(Strings.common.cancel, action: close).keyboardShortcut(.cancelAction)
				Button(Strings.common.ok, action: apply).keyboardShortcut(.defaultAction).disabled(found == nil)
			}
			.padding([.horizontal, .bottom], 20)
		}
		.frame(width: 560)
		.fixedSize(horizontal: false, vertical: true)
		.task { await load() }
	}

	private func picker(_ title: String, _ kind: Toolchain) -> some View {
		let installed = found?[kind] ?? []
		return Picker(title, selection: Binding(get: { selection[kind] ?? "" },
		                                        set: { selection[kind] = $0.isEmpty ? nil : $0 })) {
			Text(Strings.toolchains.defaultFromPath).tag("")
			ForEach(installed) { Text($0.title).tag($0.path) }
			// The saved choice stays visible before the search ends and after an uninstall.
			if let path = selection[kind], !installed.contains(where: { $0.path == path }) {
				Text(found == nil ? path : Strings.toolchains.missing(path: path)).tag(path)
			}
		}
	}

	private func load() async {
		let (login, environment) = await ToolsModel.shared.processEnvironment()
		found = await Task.detached(priority: .userInitiated) {
			var result: [Toolchain: [Installation]] = [:]
			for kind in Toolchain.allCases {
				result[kind] = Toolchains().installations(kind, path: login.values["PATH"] ?? "").map {
					Installation(path: $0, version: Toolchains.version(kind, binary: $0, environment: environment))
				}
			}
			return result
		}.value
	}

	private func apply() {
		do {
			try project.setToolchains(selection)
			close()
		} catch {
			failure = error.localizedDescription
		}
	}
}
