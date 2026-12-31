#if DEBUG
import AppKit
import Carbon.HIToolbox

/// The Settings window with code templates, and Latte with its presenter.
extension ClickCheck {
	// MARK: Settings

	func settings(_ project: Project) {
		ClickElement.wakeUp()
		app.open(project.url.appendingPathComponent("a.txt"))
		key(",", .command)
		check("⌘, opens the settings", until(3) { self.front?.title == Strings.settings.general }, front?.title ?? "")
		wait(1)
		general(project)
		editors(project)
		formatting(project)
	}

	/// The rest of the window and code templates, a scene of its own as choosing in menus takes long.
	func templates(_ project: Project) {
		ClickElement.wakeUp()
		SettingsStore().set("php", "preset", .string("nette"))
		SettingsStore().set(nil, "auto_save", .bool(true))
		tools()
		brokenFile(project)
		template(project)
	}

	/// The user's settings.json, which lies in the folder of the scene.
	private var file: SettingsFile? { SettingsFile.load(SettingsFile.userURL) }
	private var json: String { (try? String(contentsOf: SettingsFile.userURL, encoding: .utf8)) ?? "no file" }

	private func elements(_ name: String, _ role: NSAccessibility.Role? = nil) -> [ClickElement] {
		front.map { ClickElement.all(in: $0) }?.filter { (role == nil || $0.role == role?.rawValue) && $0.names.contains(name) } ?? []
	}

	private func sees(_ name: String) -> Bool { until(3) { !self.elements(name).isEmpty } }

	private func click(control name: String, _ role: NSAccessibility.Role = .button) {
		_ = until(3) { !self.elements(name, role).isEmpty }
		guard let element = elements(name, role).first else { return check("“\(name)” is there", false) }
		check("“\(name)” is enabled", element.isEnabled)
		press(at: element.center, in: element.window)
	}

	/// A button drawn by SwiftUI takes the mouse by a gesture, which these events do not start, so it is pressed as VoiceOver does it.
	private func press(card name: String) {
		_ = until(3) { !self.elements(name, .button).isEmpty }
		check("“\(name)” is pressed", elements(name, .button).first?.press() == true)
		wait(0.4)
	}

	/// The control in the row of a form with that title.
	private func control(_ title: String, _ role: NSAccessibility.Role) -> ClickElement? {
		guard let window = front, let label = elements(title, .staticText).first else { return nil }
		return ClickElement.all(in: window).first { $0.role == role.rawValue && abs($0.center.y - label.center.y) < 12 && $0.center.x > label.center.x }
	}

	private func choose(_ title: String, inRow row: String) {
		_ = until(3) { self.control(row, .popUpButton) != nil }
		guard let popUp = control(row, .popUpButton) else { return check("the row “\(row)” is there", false) }
		choose(title, at: popUp.center, in: popUp.window)
	}

	private func general(_ project: Project) {
		choose(Int64(2048 << 20).formatted(.byteCount(style: .memory).locale(L10n.current.locale)), inRow: Strings.settings.historyLimit)
		check("the limit of Local History is written", file?.localHistoryLimit == 2048, json)
		check("the size of Local History is counted", until(3) { self.elements("…").isEmpty })
		picture("general", of: front)

		let other = AppLanguage.choices.first { $0.code != L10n.current.language && $0.code != AppLanguage.resolve(nil) }
		choose(other?.name ?? "", inRow: Strings.settings.language)
		check("another language asks about the restart", until(2) { self.elements(Strings.settings.restartQuestion).isEmpty == false })
		picture("language", of: front)
		if let sheet = front, let later = button(Strings.settings.later, in: sheet.contentView) { click(later) }
		check("Later keeps it for the next start", until(2) { self.elements(Strings.settings.restartQuestion).isEmpty } && file?.language == other?.code, json)
		choose(Strings.settings.systemDefault, inRow: Strings.settings.language)
		if elements(Strings.settings.restartQuestion).isEmpty == false, let later = button(Strings.settings.later, in: front?.contentView) { click(later) }
		check("the language of the system leaves the file", file?.language == nil, json)
	}

	private func editors(_ project: Project) {
		click(control: Strings.settings.editor, .radioButton)
		let size = EditorView.editorFont.pointSize
		choose("18", inRow: Strings.settings.size)
		check("the size is in settings.json", file?.fontSize == 18, json)
		check("the open file has it at once", EditorView.editorFont.pointSize == 18, EditorView.editorFont.pointSize)
		choose("\(Int(EditorView.defaultFontSize))", inRow: Strings.settings.size)
		check("the default size leaves the file", file?.fontSize == nil && EditorView.editorFont.pointSize == size, json)
		press(card: Strings.settings.colorsVivid)
		_ = until(2) { EditorView.codeColors == .vivid }
		check("the colours are in settings.json and in the open file", file?.colorTheme == "vivid" && EditorView.codeColors == .vivid, json)
		press(card: Strings.settings.colorsMuted)
		check("the default colours leave the file", file?.colorTheme == nil && EditorView.codeColors == .muted, json)
		choose("Menlo", inRow: Strings.settings.font)
		check("the font is in settings.json", file?.fontFamily == "Menlo", json)
		choose(Strings.settings.automatic, inRow: Strings.settings.font)
		check("Automatic takes it out", file?.fontFamily == nil, json)
		picture("editor", of: front)
		// A switch takes the mouse by a gesture, which these events do not start.
		(control(Strings.settings.saveFilesAutomatically, .checkBox)?.object as? NSSwitch)?.performClick(nil)
		wait(0.4)
		check("saving by itself is on", file?.autoSave == true, json)
		key("w", .command)
		check("⌘W closes only the settings", until(2) { self.front === self.window } && shell.tabs.count == 1)
		write("x")
		app.open(project.url.appendingPathComponent("b.txt"))
		check("leaving a tab saves it", until(2) { output(project, ["diff", "--name-only"]) == "a.txt\n" }, output(project, ["diff", "--name-only"]))
	}

	private func formatting(_ project: Project) {
		key(",", .command)
		_ = until(2) { self.front !== self.window }
		click(control: Strings.settings.formatting, .radioButton)
		check("the title follows the tab", front?.title == Strings.settings.formatting, front?.title ?? "")
		choose(Strings.settings.formatTheFile, inRow: Strings.settings.formatOnSave)
		check("it holds for all languages", file?.format["*"]?["format_on_save"] == "true", json)
		check("the window says when it applies", !(front.map { ClickElement.all(in: $0) } ?? []).filter { $0.names.contains { $0.contains(Strings.settings.formatOnSaveInfo) } }.isEmpty)
		choose("PHP", inRow: Strings.settings.language)
		check("PHP has its coding standard", sees(Strings.settings.codingStandard))
		choose("Nette", inRow: Strings.settings.codingStandard)
		choose(Strings.settings.spaces, inRow: Strings.settings.indentWith)
		choose("2", inRow: Strings.settings.indentSize)
		let php = file?.format["php"] ?? [:]
		check("they are written for PHP only", php["preset"] == "nette" && php["indent_style"] == "space" && php["indent_size"] == "2" && file?.format["*"]?.count == 1, json)
		wait(0.5)
		picture("formatting", of: front)
		choose(Strings.settings.default, inRow: Strings.settings.indentWith)
		check("Default takes one out", file?.format["php"]?["indent_style"] == nil, json)
		key("w", .command)
		let run = project.url.appendingPathComponent("src/Run.php")
		app.open(run)
		wait(1)
		click(shell.current?.editor, on: "return")
		write("/")
		key(kVK_Delete)
		write(";")
		// On save only the formatter of a configured project does it, which the window says.
		key("l", [.command, .option])
		check("⌥⌘L formats the file", until(5) { self.shell.current?.editor.rope.string.contains("function run($a)") == true }, shell.current?.editor.rope.string ?? "")
		key("s", .command)
	}

	private func tools() {
		key(",", .command)
		_ = until(2) { self.front !== self.window }
		click(control: Strings.settings.tools, .radioButton)
		check("the tools are found", until(10) { ToolsModel.shared.checks["git"]?.path != nil })
		check("git is in the list", sees("git"))
		click(control: Strings.common.checkAgain)
		check("they can be checked again", until(10) { !ToolsModel.shared.checking })
		picture("tools", of: front)
		click(control: Strings.updates.title, .radioButton)
		check("the updates have their tab", front?.title == Strings.updates.title && sees(Strings.updates.currentVersion), front?.title ?? "")
		picture("updates", of: front)
	}

	private func brokenFile(_ project: Project) {
		let good = json
		click(control: Strings.settings.editor, .radioButton)
		click(control: Strings.settings.openSettingsJson)
		check("settings.json opens in the editor", until(2) { self.shell.current?.tabTitle == "settings.json" || self.app.documents.contains { $0.tabTitle == "settings.json" } }, app.documents.map(\.tabTitle))
		try? Data((good + "{").utf8).write(to: SettingsFile.userURL)
		if front?.title != Strings.settings.editor { key(",", .command) }
		check("a broken file is told", sees(Strings.settings.invalidSettingsFile))
		check("and nothing can be changed", control(Strings.settings.size, .popUpButton)?.isEnabled == false)
		wait(1)
		let content = front?.contentViewController?.children.first { $0.view.window != nil }
		check("the window grows with the warning", content.map { $0.preferredContentSize.height <= $0.view.frame.height + 1 } == true, "\(content?.preferredContentSize ?? .zero) in \(content?.view.frame ?? .zero)")
		let toggle = control(Strings.settings.saveFilesAutomatically, .checkBox)?.object as? NSSwitch
		check("a switch that is on is shown so", toggle?.state == .on, toggle?.state.rawValue ?? -9)
		picture("broken", of: front)
		try? Data(good.utf8).write(to: SettingsFile.userURL)
		key("w", .command)
		key(",", .command)
		check("a corrected one works again", until(3) { self.control(Strings.settings.size, .popUpButton)?.isEnabled == true })
		key("w", .command)
	}

	private func template(_ project: Project) {
		app.open(project.url.appendingPathComponent("src/Run.php"))
		wait(0.5)
		command(Strings.templates.menu)
		check("the templates open", until(2) { self.window.attachedSheet != nil })
		click(all(NSButton.self, in: window.attachedSheet?.contentView ?? NSView()).first { $0.toolTip == Strings.common.add })
		check("a new one waits for its name", button(Strings.common.save)?.isEnabled == false)
		write("1x")
		check("a wrong name cannot be saved", button(Strings.common.save)?.isEnabled == false)
		write("logit", replacing: true)
		if let code = all(NSTextView.self, in: window.attachedSheet?.contentView ?? NSView()).first(where: { $0.accessibilityLabel() == Strings.templates.code }) {
			click(code)
			write("error_log($1);$0")
		}
		picture("templates", of: front)
		click(button(Strings.common.save))
		check("it is saved", until(2) { self.window.attachedSheet == nil } && file?.templates.first?.name == "logit" && file?.templates.first?.language == "php", json)
		check("the other settings stay", file?.format["php"]?["preset"] == "nette", json)
		dismiss()
		click(shell.current?.editor, on: "return")
		write("logit")
		wait(1)
		picture("expanding", of: front)
		key(kVK_Tab)
		write("7")
		check("its name and Tab write the code", shell.current?.editor.rope.string.contains("error_log(7);") == true, shell.current?.editor.rope.string ?? "")
	}

	// MARK: Latte

	func latte(_ project: Project) {
		let home = "app/templates/Home/", presenter = "app/presenters/HomePresenter.php"
		func editor() -> EditorView? { shell.current?.editor }
		func title() -> String { shell.current?.tabTitle ?? "" }
		func place() -> String { title() + ": " + line(editor()) }
		func text(_ path: String) -> String {
			let url = project.url.appendingPathComponent(path)
			return FileDocument.document(for: url)?.text.rope.string ?? (try? String(contentsOf: url, encoding: .utf8)) ?? ""
		}
		func show(_ path: String) {
			app.open(project.url.appendingPathComponent(path))
			wait(0.6)
		}
		/// ⌘-click and back.
		func goes(_ words: String, _ after: Int, to file: String, _ found: String) {
			click(editor(), on: words, after: after, .command)
			check("⌘-click on “\(words)” goes to its place", until(4) { title() == file && self.line(editor()).contains(found) }, place())
			key(kVK_ANSI_LeftBracket, .command)
			check("and ⌘[ back", until(2) { title() == "default.latte" }, title())
		}
		func rename(_ words: String, _ after: Int, to name: String) {
			click(editor(), on: words, after: after)
			key(kVK_F6, .shift)
			check("⇧F6 on “\(words)” asks for the name", until(5) { self.window.attachedSheet != nil })
			wait(1)
			write(name, replacing: true)
			wait(1)
			picture("rename-\(name)", of: front)
			key(kVK_Return)
			check("and the sheet closes", until(5) { self.window.attachedSheet == nil })
			dismiss()
		}
		show(home + "default.latte")
		wait(3) // the classes are read meanwhile
		check("nothing is wrong in the template", shell.current?.editor.document.diagnostics.isEmpty == true, shell.current?.editor.document.diagnostics ?? [])
		goes("$headline", 3, to: "HomePresenter.php", "template->headline")
		goes("detail, 5", 2, to: "HomePresenter.php", "renderDetail")
		goes("part.latte", 2, to: "part.latte", "part")
		// Lines that are not saved yet move everything under them.
		show(presenter)
		click(editor(), on: "public function renderDefault")
		write("// one")
		key(kVK_Return)
		show(home + "default.latte")
		goes("detail, 5", 2, to: "HomePresenter.php", "renderDetail")
		goes("contact}", 2, to: "HomePresenter.php", "createComponentContact")
		goes("input mail", 8, to: "HomePresenter.php", "addText")
		key("p", [.command, .control])
		check("⌃⌘P goes to the presenter", until(4) { title() == "HomePresenter.php" }, title())
		click(editor(), on: "renderDetail", after: 2)
		key("p", [.command, .control])
		check("and from an action to its template", until(4) { title() == "detail.latte" }, title())

		show(home + "default.latte")
		click(editor(), on: "</p>")
		write("{$hea")
		check("a variable is offered", until(3) { NSApp.windows.contains { $0.isVisible && $0 !== self.window && self.rows(in: $0.contentView ?? NSView()).contains { $0.contains("headline") } } })
		picture("completion")
		key(kVK_Return)
		check("Return writes it", text(home + "default.latte").contains("<p>{$headline"), text(home + "default.latte"))
		write("}{$hero->ni")
		wait(1)
		key(kVK_Return)
		check("a property of its class too", text(home + "default.latte").contains("{$hero->nick"), text(home + "default.latte"))
		write("}{link nowhere}")
		check("a link to nowhere is told", until(5) { editor()?.document.diagnostics.isEmpty == false }, "no problem")
		picture("problem")
		for _ in 0..<"{link nowhere}".count { key(kVK_Delete) }
		check("and it goes with the link", until(5) { editor()?.document.diagnostics.isEmpty == true }, editor()?.document.diagnostics ?? [])
		key("s", .command)

		click(editor(), on: "$headline", after: 3)
		key(kVK_F7, .option)
		check("⌥F7 lists the variable in both files", until(5) { self.rows(in: project.usages.view).contains { $0.contains("template->headline") } }, rows(in: project.usages.view))
		rename("$headline", 3, to: "heading")
		check("the variable has its new name everywhere", text(presenter).contains("template->heading ") && !text(home + "default.latte").contains("$headline"), text(presenter))
		rename("input mail", 8, to: "email")
		check("the field too", text(presenter).contains("\"email\"") && text(home + "default.latte").contains("{input email}"), text(home + "default.latte"))
		rename("detail, 5", 2, to: "show")
		check("the action too, with its template", text(presenter).contains("renderShow") && text(home + "default.latte").contains("\"show, 5\"") && exists(project, home + "show.latte") && !exists(project, home + "detail.latte"), text(home + "default.latte"))
		rename("part.latte", 2, to: "row")
		check("the included file too", exists(project, home + "row.latte") && text(home + "default.latte").contains("row.latte"), text(home + "default.latte"))
		show(home + "default.latte")
		click(editor(), on: "contact}", after: 2)
		rename("contact}", 2, to: "message")
		check("the component too", text(presenter).contains("createComponentMessage") && text(home + "default.latte").contains("{form message}"), text(home + "default.latte"))
		check("nothing is wrong after it all", until(4) { editor()?.document.diagnostics.isEmpty == true }, editor()?.document.diagnostics ?? [])
		picture("end")
	}
}
#endif
