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
	@State private var phpService: String?
	/// The services of the project's Compose file; nil before they are read.
	@State private var services: [String]?
	@State private var found: [Toolchain: [Installation]]?
	@State private var failure: String?
	@State private var loading = true

	init(project: Project, close: @escaping () -> Void) {
		self.project = project
		self.close = close
		_selection = State(initialValue: Toolchains.selection(project: project.url))
		_phpService = State(initialValue: project.phpService)
	}

	var body: some View {
		VStack(spacing: 0) {
			Form {
				Section {
					phpPicker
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
				if loading { ProgressView().controlSize(.small) }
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

	/// An installation of this Mac, or the PHP of a Compose service (its tag is no path).
	private var phpPicker: some View {
		let prefix = "service:"
		let installed = found?[.php] ?? []
		let choice = Binding(get: { phpService.map { prefix + $0 } ?? selection[.php] ?? "" }, set: { value in
			if value.hasPrefix(prefix) {
				phpService = String(value.dropFirst(prefix.count))
			} else {
				phpService = nil
				selection[.php] = value.isEmpty ? nil : value
			}
		})
		return Picker("PHP", selection: choice) {
			Text(Strings.toolchains.defaultFromPath).tag("")
			ForEach(installed) { Text($0.title).tag($0.path) }
			if phpService == nil, let path = selection[.php], !installed.contains(where: { $0.path == path }) {
				Text(found == nil ? path : Strings.toolchains.missing(path: path)).tag(path)
			}
			ForEach(services ?? [], id: \.self) { Text(Strings.docker.phpIn(name: $0)).tag(prefix + $0) }
			if let name = phpService, services?.contains(name) != true {
				Text(Strings.docker.phpIn(name: name)).tag(prefix + name)
			}
		}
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
		defer { loading = false }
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
		guard let docker = login.which("docker"), Compose.isConfigured(project.url) else { return }
		let tool = DockerTool(path: docker, environment: environment), root = project.url
		services = await Task.detached(priority: .userInitiated) {
			(try? tool.composeConfiguration(root).get())?.map(\.name)
		}.value
	}

	private func apply() {
		do {
			try project.setToolchains(selection, phpService: phpService)
			close()
		} catch {
			failure = error.localizedDescription
		}
	}
}
