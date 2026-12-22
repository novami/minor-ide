import AppKit

/// Format › Set Up PHP Formatter…: installs a formatter in the project with Composer and creates its
/// configuration. It runs in the project's terminal, where its progress and questions show.
extension DocumentWindow {
	@objc func setUpPHPFormatter(_ sender: Any?) {
		guard let project, project.isTrusted else { return NSSound.beep() }
		let form = PHPFormatterForm(configured: PHPFormatter.configuration(in: project.url)?.tool)
		let alert = NSAlert()
		alert.messageText = Strings.menu.setUpFormatter
		alert.informativeText = form.configured == nil ? Strings.codeActions.setUpFormatterInfo : Strings.codeActions.setUpFormatterMissing
		alert.accessoryView = form.view
		alert.addButton(withTitle: Strings.languageServers.install)
		alert.addButton(withTitle: Strings.common.cancel)
		alert.beginSheetModal(for: window) { [weak self] response in
			MainActor.assumeIsolated {
				guard let self, response == .alertFirstButtonReturn, let project = self.project, project.isTrusted else { return }
				let tool = form.tool, createsConfiguration = form.createsConfiguration
				// A configuration without its tool would stop the built-in formatting.
				self.run(.composerRequire(tool.package)) { [weak self] in
					guard createsConfiguration, project.isTrusted, PHPFormatter.configuration(in: project.url) == nil else { return }
					// As a new PHP file of the project would be written.
					let format = FileDocument.resolve(path: project.url.appendingPathComponent("new.php").path, detected: nil).settings
					let own = SettingsFile.load(project.url.appendingPathComponent(".minoride/settings.json"))
					let preset = own?.format["php"]?["preset"] ?? SettingsFile.load(SettingsFile.userURL)?.format["php"]?["preset"]
					do {
						try tool.createConfiguration(in: project.url, isNette: preset == "nette", usesTabs: format.indentStyle == .tab)
					} catch {
						WorkspaceEditor.report(error.localizedDescription, in: self?.window)
					}
				}
			}
		}
	}
}

/// The choices of the dialog. A project with a configuration keeps its tool.
@MainActor
final class PHPFormatterForm: NSObject {
	let configured: PHPFormatter.Tool?
	let view = NSStackView()
	private let popup = NSPopUpButton()
	private let checkbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
	private static let tools: [(tool: PHPFormatter.Tool, title: String)] = [(.csFixer, "PHP CS Fixer"), (.dressCode, "DressCode (PHP 8.4+)")]

	init(configured: PHPFormatter.Tool?) {
		self.configured = configured
		super.init()
		popup.addItems(withTitles: Self.tools.map(\.title))
		popup.selectItem(at: Self.tools.firstIndex { $0.tool == configured } ?? 0)
		popup.isEnabled = configured == nil
		popup.target = self
		popup.action = #selector(toolChanged(_:))
		popup.setAccessibilityLabel(Strings.menu.setUpFormatter)
		checkbox.state = .on
		checkbox.isHidden = configured != nil
		view.orientation = .vertical
		view.alignment = .leading
		view.spacing = 8
		view.setViews([popup, checkbox], in: .top)
		toolChanged(nil)
		view.frame = NSRect(origin: .zero, size: NSSize(width: 360, height: view.fittingSize.height))
	}

	var tool: PHPFormatter.Tool { Self.tools[max(popup.indexOfSelectedItem, 0)].tool }
	var createsConfiguration: Bool { configured == nil && checkbox.state == .on }

	@objc private func toolChanged(_ sender: Any?) {
		checkbox.title = Strings.codeActions.createConfiguration(name: tool.configurationFile)
	}
}
