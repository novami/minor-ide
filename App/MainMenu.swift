import AppKit
import Carbon

/// Standard macOS menu bar (Apple HIG): app, File, Edit, View, Window and Help, and between them what an editor of code adds.
/// The shortcuts of those additions are the ones widespread among IDEs, so the hands need not relearn them.
/// Items without a responder that implements their action stay disabled automatically.
@MainActor
enum MainMenu {
	static func build(target: AppDelegate) -> NSMenu {
		let main = NSMenu()

		main.add(submenu: "MinorIDE") { m in
			m.item(Strings.menu.aboutMinoride, #selector(AppDelegate.showAbout(_:)), target: target)
			m.addItem(.separator())
			m.item(Strings.menu.settings, #selector(AppDelegate.showSettings(_:)), ",", target: target)
			m.item(Strings.menu.secureKeyboardEntry, #selector(AppDelegate.toggleSecureKeyboardEntry(_:)), target: target)
			m.addItem(.separator())
			let services = m.item(Strings.menu.services, nil)
			services.representedObject = MenuIcons.Symbol(name: "gearshape.2")
			services.submenu = NSMenu()
			NSApp.servicesMenu = services.submenu
			m.addItem(.separator())
			m.item(Strings.menu.hideMinoride, #selector(NSApplication.hide(_:)), "h")
			m.item(Strings.menu.hideOthers, #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
			m.item(Strings.menu.showAll, #selector(NSApplication.unhideAllApplications(_:)))
			m.addItem(.separator())
			m.item(Strings.menu.quitMinoride, #selector(NSApplication.terminate(_:)), "q")
			// Title set in validateMenuItem: the opposite of the macOS setting for this quit.
			m.item(Strings.menu.quitAndKeepWindows, #selector(AppDelegate.quitTogglingKeepWindows(_:)), "q", [.command, .option], target: target).isAlternate = true
		}

		main.add(submenu: Strings.menu.file) { m in
			m.item(Strings.menu.new, #selector(AppDelegate.newDocument(_:)), "n", target: target)
			let scratches = m.item(Strings.menu.scratchFiles, nil)
			scratches.representedObject = MenuIcons.Symbol(name: "note.text")
			let scratchMenu = ScratchMenu(target: target)
			scratchMenu.delegate = scratchMenu
			scratches.submenu = scratchMenu
			m.item(Strings.welcome.open.withEllipsis, #selector(AppDelegate.openDocument(_:)), "o", target: target)
			m.item(Strings.quickOpen.openQuickly.withEllipsis, #selector(DocumentWindow.openQuickly(_:)), "o", [.command, .shift])
			m.item(Strings.clone.title.withEllipsis, #selector(AppDelegate.cloneRepository(_:)), target: target)
			let recent = m.item(Strings.menu.openRecent, nil)
			recent.representedObject = MenuIcons.Symbol(name: "clock")
			let recentMenu = RecentMenu(target: target)
			recentMenu.delegate = recentMenu
			recent.submenu = recentMenu
			m.addItem(.separator())
			m.item(Strings.menu.close, #selector(NSWindow.performClose(_:)), "w")
			m.item(Strings.menu.reopenClosedTab, #selector(AppDelegate.reopenClosedTab(_:)), "t", [.command, .shift], target: target)
			m.item(Strings.common.save, #selector(AppDelegate.saveDocument(_:)), "s", target: target)
			m.item(Strings.menu.saveAs, #selector(AppDelegate.saveDocumentAs(_:)), "s", [.command, .shift], target: target)
			m.addItem(.separator())
			m.item(Strings.server.uploadToServer.withEllipsis, #selector(DocumentWindow.uploadToServer(_:)))
			m.addItem(.separator())
			m.add(submenu: Strings.menu.localHistory, symbol: "clock.arrow.circlepath") { m in
				m.item(Strings.menu.localHistory.withEllipsis, #selector(DocumentWindow.showLocalHistory(_:)))
				m.item(Strings.localHistory.ofProject.withEllipsis, #selector(DocumentWindow.showProjectHistory(_:)))
				m.item(Strings.localHistory.restoreDeletedFiles.withEllipsis, #selector(DocumentWindow.showDeletedFiles(_:)))
			}
			m.addItem(.separator())
			m.add(submenu: Strings.compare.compare, symbol: "doc.on.doc") { m in
				m.item(Strings.compare.withFile.withEllipsis, #selector(DocumentWindow.compareWithFile(_:)))
				m.item(Strings.compare.compareFolders.withEllipsis, #selector(AppDelegate.compareFolders(_:)), target: target)
			}
			m.addItem(.separator())
			m.item(Strings.toolchains.menu, #selector(DocumentWindow.showToolchains(_:)))
			m.item(Strings.menu.trustProject, #selector(DocumentWindow.toggleProjectTrust(_:)))
		}

		main.add(submenu: Strings.menu.edit) { m in
			m.item(Strings.menu.undo, Selector(("undo:")), "z")
			m.item(Strings.menu.redo, Selector(("redo:")), "z", [.command, .shift])
			m.addItem(.separator())
			m.item(Strings.common.cut, #selector(NSText.cut(_:)), "x")
			m.item(Strings.common.copy, #selector(NSText.copy(_:)), "c")
			m.item(Strings.common.paste, #selector(NSText.paste(_:)), "v")
			m.item(Strings.menu.pasteFromHistory, #selector(EditorView.pasteFromHistory(_:)), "v", [.command, .shift])
			m.item(Strings.menu.selectAll, #selector(NSText.selectAll(_:)), "a")
			m.addItem(.separator())
			m.item(Strings.menu.extendSelection, #selector(EditorView.extendSelection(_:)), functionKeyString(NSUpArrowFunctionKey), .option)
			m.item(Strings.menu.shrinkSelection, #selector(EditorView.shrinkSelection(_:)), functionKeyString(NSDownArrowFunctionKey), .option)
			m.item(Strings.menu.selectNextOccurrence, #selector(EditorView.selectNextOccurrence(_:)), "g", .control)
			m.item(Strings.menu.selectAllOccurrences, #selector(EditorView.selectAllOccurrences(_:)), "g", [.control, .command])
			m.addItem(.separator())
			let find = m.item(Strings.common.find, nil)
			find.representedObject = MenuIcons.Symbol(name: "magnifyingglass")
			find.submenu = NSMenu(title: Strings.common.find)
			find.menuOrEmpty.item(Strings.common.find.withEllipsis, #selector(DocumentWindow.showFind(_:)), "f")
			find.menuOrEmpty.item(Strings.menu.findAndReplace, #selector(DocumentWindow.showFindAndReplace(_:)), "r")
			find.menuOrEmpty.item(Strings.findInFiles.title.withEllipsis, #selector(DocumentWindow.findInProject(_:)), "f", [.command, .shift])
			find.menuOrEmpty.item(Strings.find.findNext, #selector(DocumentWindow.findNextMatch(_:)), "g")
			find.menuOrEmpty.item(Strings.find.findPrevious, #selector(DocumentWindow.findPreviousMatch(_:)), "g", [.command, .shift])
			find.menuOrEmpty.item(Strings.menu.useSelectionForFind, #selector(DocumentWindow.useSelectionForFind(_:)))
			find.menuOrEmpty.item(Strings.menu.useSelectionForReplace, #selector(DocumentWindow.useSelectionForReplace(_:)), "e", [.command, .shift])
			find.menuOrEmpty.item(Strings.menu.jumpToSelection, #selector(NSResponder.centerSelectionInVisibleArea(_:)), "j")
		}

		main.add(submenu: Strings.menu.code) { m in
			m.item(Strings.menu.showCompletions, #selector(EditorView.showCompletions(_:)), " ", .control)
			m.item(Strings.menu.surround.withEllipsis, #selector(DocumentWindow.surroundWith(_:)), "t", [.command, .option])
			m.item(Strings.templates.menu, #selector(DocumentWindow.editCodeTemplates(_:)))
			m.item(Strings.menu.showParameterInfo, #selector(DocumentWindow.showParameterInfo(_:)), "p")
			m.item(Strings.menu.showDocumentation, #selector(DocumentWindow.showDocumentation(_:)), "j", .control)
			m.addItem(.separator())
			m.add(submenu: Strings.menu.lines, symbol: "text.alignleft") { m in
				let up = functionKeyString(NSUpArrowFunctionKey), down = functionKeyString(NSDownArrowFunctionKey)
				KeyboardLayout.bind(m.item(Strings.menu.commentSelection, #selector(EditorView.toggleComment(_:)), "/"), keyCode: UInt16(kVK_ANSI_Slash))
				m.item(Strings.menu.duplicateLine, #selector(EditorView.duplicateLines(_:)), "d")
				m.item(Strings.menu.moveLineUp, #selector(EditorView.moveLinesUp(_:)), up, [.option, .shift])
				m.item(Strings.menu.moveLineDown, #selector(EditorView.moveLinesDown(_:)), down, [.option, .shift])
			}
			m.addItem(.separator())
			m.item(Strings.menu.formatCode, #selector(DocumentWindow.formatCode(_:)), "l", [.command, .option])
			m.item(Strings.menu.setUpFormatter.withEllipsis, #selector(DocumentWindow.setUpPHPFormatter(_:)))
			m.addItem(.separator())
			let eol = m.item(Strings.settings.lineEndings.titleCased, nil)
			eol.representedObject = MenuIcons.Symbol(name: "return")
			eol.submenu = NSMenu()
			for (title, value) in [(Strings.format.lineEndingLF, "lf"), (Strings.format.lineEndingCRLF, "crlf"), (Strings.format.lineEndingCR, "cr")] {
				eol.menuOrEmpty.item(title, #selector(AppDelegate.setLineEnding(_:)), target: target).representedObject = value
			}
			let indent = m.item(Strings.format.indentation, nil)
			indent.representedObject = MenuIcons.Symbol(name: "increase.indent")
			indent.submenu = NSMenu()
			for (title, tag) in [(Strings.format.tabs, 0), (Strings.menu.twoSpaces, 2), (Strings.menu.fourSpaces, 4)] {
				indent.menuOrEmpty.item(title, #selector(AppDelegate.setIndent(_:)), target: target).tag = tag
			}
			let width = indent.menuOrEmpty.item(Strings.settings.tabWidth.titleCased, nil)
			width.representedObject = MenuIcons.Symbol(name: "arrow.left.and.right")
			width.submenu = NSMenu()
			for w in [2, 4, 8] {
				width.menuOrEmpty.item("\(w)", #selector(AppDelegate.setTabWidth(_:)), target: target).tag = w
			}
			indent.menuOrEmpty.addItem(.separator())
			indent.menuOrEmpty.item(Strings.format.convertIndentation, #selector(EditorView.convertIndentation(_:)))
			m.addItem(.separator())
			m.add(submenu: Strings.menu.checkProject, symbol: "stethoscope") { m in
				m.item(Strings.phpstan.analyzeProject, #selector(DocumentWindow.analyzeProject(_:)))
				m.item(Strings.golangci.analyzeProject, #selector(DocumentWindow.analyzeGoProject(_:)))
				m.item(Strings.oxlint.analyzeProject, #selector(DocumentWindow.analyzeScripts(_:)))
			}
		}

		main.add(submenu: Strings.menu.view) { m in
			m.item(Strings.menu.showSidebar, #selector(NSSplitViewController.toggleSidebar(_:)), "1")
			m.item(Strings.panel.showRightPanel, #selector(DocumentWindow.toggleRightPanel(_:)), "i", [.command, .control])
			KeyboardLayout.bind(m.item(Strings.panel.showBottomPanel, #selector(DocumentWindow.toggleBottomPanel(_:)), "`", .control), keyCode: UInt16(kVK_ANSI_Grave))
			m.item(Strings.menu.newTerminalTab, #selector(DocumentWindow.newTerminalTab(_:)), functionKeyString(NSF12FunctionKey), .option)
			let panels = m.item(Strings.panel.panels, nil)
			panels.representedObject = MenuIcons.Symbol(name: "rectangle.bottomthird.inset.filled")
			panels.submenu = NSMenu(title: Strings.panel.panels)
			addPanels(to: panels.menuOrEmpty)
			m.addItem(.separator())
			m.item(Strings.menu.splitSideBySide, #selector(DocumentWindow.splitEditorSideBySide(_:)))
			m.item(Strings.menu.splitTopBottom, #selector(DocumentWindow.splitEditorTopAndBottom(_:)))
			m.item(Strings.menu.closeEditorSplit, #selector(DocumentWindow.closeEditorSplit(_:)))
			m.addItem(.separator())
			m.item(Strings.menu.markdownPreview, #selector(DocumentWindow.showMarkdownPreview(_:)))
			m.addItem(.separator())
			m.item(Strings.settings.wrapLines.titleCased, #selector(AppDelegate.toggleWrapLines(_:)), target: target)
			m.item(Strings.menu.showHints, #selector(AppDelegate.toggleInlayHints(_:)), target: target)
			let folding = m.item(Strings.menu.codeFolding, nil)
			folding.representedObject = MenuIcons.Symbol(name: "chevron.up.chevron.down")
			folding.submenu = NSMenu(title: Strings.menu.codeFolding)
			let left = functionKeyString(NSLeftArrowFunctionKey), right = functionKeyString(NSRightArrowFunctionKey)
			KeyboardLayout.bind(folding.menuOrEmpty.item(Strings.menu.fold, #selector(EditorView.fold(_:)), "-"), keyCode: UInt16(kVK_ANSI_Minus))
			KeyboardLayout.bind(folding.menuOrEmpty.item(Strings.menu.unfold, #selector(EditorView.unfold(_:)), "="), keyCode: UInt16(kVK_ANSI_Equal))
			folding.menuOrEmpty.item(Strings.menu.foldAll, #selector(EditorView.foldAll(_:)), left, [.command, .option, .shift])
			folding.menuOrEmpty.item(Strings.menu.unfoldAll, #selector(EditorView.unfoldAll(_:)), right, [.command, .option, .shift])
			m.addItem(.separator())
			m.item(Strings.menu.customizeToolbar.withEllipsis, #selector(NSWindow.runToolbarCustomizationPalette(_:)))
			// AppKit adds only a hidden fn-key variant of this item, so the visible one must be ours.
			m.item(Strings.menu.enterFullScreen, #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])
		}

		main.add(submenu: Strings.menu.navigate) { m in
			KeyboardLayout.bind(m.item(Strings.menu.back, #selector(DocumentWindow.navigateBack(_:)), "["), keyCode: UInt16(kVK_ANSI_LeftBracket))
			KeyboardLayout.bind(m.item(Strings.menu.forward, #selector(DocumentWindow.navigateForward(_:)), "]"), keyCode: UInt16(kVK_ANSI_RightBracket))
			m.item(Strings.quickOpen.recentFiles.withEllipsis, #selector(DocumentWindow.showRecentFiles(_:)), "e")
			// Shift pressed twice is no key equivalent, so it is told by a badge.
			m.item(Strings.quickOpen.searchEverywhere.withEllipsis, #selector(DocumentWindow.searchEverywhere(_:))).badge = NSMenuItemBadge(string: "⇧⇧")
			m.item(Strings.quickOpen.goToSymbol.withEllipsis, #selector(DocumentWindow.goToSymbol(_:)), "o", [.command, .option])
			m.item(Strings.quickOpen.netteServices.withEllipsis, #selector(DocumentWindow.showNetteServices(_:)))
			m.addItem(.separator())
			m.item(Strings.menu.jumpToDefinition, #selector(DocumentWindow.jumpToDefinition(_:)), "b")
			m.add(submenu: Strings.menu.goToRelated, symbol: "arrow.turn.up.right") { m in
				m.item(Strings.menu.jumpToImplementation, #selector(DocumentWindow.jumpToImplementation(_:)), "b", [.command, .option])
				m.item(Strings.menu.jumpToTypeDefinition, #selector(DocumentWindow.jumpToTypeDefinition(_:)), "b", [.command, .shift])
				m.item(Strings.menu.goToCounterpart, #selector(DocumentWindow.jumpToCounterpart(_:)), "p", [.command, .control])
				m.item(Strings.menu.goToTest, #selector(DocumentWindow.jumpToTest(_:)))
			}
			m.item(Strings.menu.findUsages, #selector(DocumentWindow.findUsages(_:)), functionKeyString(NSF7FunctionKey), .option)
			m.item(Strings.menu.goToLine.withEllipsis, #selector(DocumentWindow.goToLine(_:)), "l")
			m.addItem(.separator())
			m.add(submenu: Strings.panel.problems, symbol: "exclamationmark.triangle") { m in
				let f2 = functionKeyString(NSF2FunctionKey)
				m.item(Strings.menu.nextProblem, #selector(DocumentWindow.nextProblem(_:)), f2, [])
				m.item(Strings.menu.previousProblem, #selector(DocumentWindow.previousProblem(_:)), f2, .shift)
			}
			m.addItem(.separator())
			m.add(submenu: Strings.panel.bookmarks, symbol: "bookmark") { m in
				let f3 = functionKeyString(NSF3FunctionKey)
				m.item(Strings.menu.toggleBookmark, #selector(EditorView.toggleBookmark(_:)), f3, .command)
				m.item(Strings.menu.nextBookmark, #selector(DocumentWindow.nextBookmark(_:)), f3, [])
				m.item(Strings.menu.previousBookmark, #selector(DocumentWindow.previousBookmark(_:)), f3, .shift)
			}
			m.addItem(.separator())
			m.add(submenu: Strings.panel.hierarchyTab, symbol: "point.3.connected.trianglepath.dotted") { m in
				m.item(Strings.menu.showTypeHierarchy, #selector(DocumentWindow.showTypeHierarchy(_:)), "h", .control)
				m.item(Strings.menu.showCallHierarchy, #selector(DocumentWindow.showCallHierarchy(_:)), "h", [.control, .option])
			}
		}

		main.add(submenu: Strings.menu.refactor) { m in
			m.item(Strings.menu.quickActions, #selector(DocumentWindow.showQuickActions(_:)), "\r", .option)
			m.addItem(.separator())
			m.item(Strings.codeActions.rename.withEllipsis, #selector(DocumentWindow.renameSymbol(_:)), functionKeyString(NSF6FunctionKey), .shift)
			m.item(Strings.menu.moveClass, #selector(DocumentWindow.moveClass(_:)))
			m.item(Strings.menu.changeSignature, #selector(DocumentWindow.changeSignature(_:)))
			m.addItem(.separator())
			m.add(submenu: Strings.menu.extract, symbol: "arrow.up.right.square") { m in
				m.item(Strings.menu.extractMethod, #selector(DocumentWindow.extractMethod(_:)), "m", [.command, .option])
				m.item(Strings.menu.extractVariable, #selector(DocumentWindow.extractVariable(_:)), "v", [.command, .option])
				m.item(Strings.menu.extractConstant, #selector(DocumentWindow.extractConstant(_:)), "c", [.command, .option])
				m.item(Strings.menu.extractProperty, #selector(DocumentWindow.extractProperty(_:)), "f", [.command, .option])
				m.item(Strings.menu.extractParameter, #selector(DocumentWindow.extractParameter(_:)), "p", [.command, .option])
			}
			m.item(Strings.menu.inline, #selector(DocumentWindow.inlineSymbol(_:)), "n", [.command, .option])
			m.addItem(.separator())
			m.item(Strings.menu.safeDelete, #selector(DocumentWindow.safeDelete(_:)))
			m.addItem(.separator())
			m.item(Strings.menu.undoLastRefactoring, #selector(DocumentWindow.undoRefactoring(_:)))
			m.item(Strings.menu.redoLastRefactoring, #selector(DocumentWindow.redoRefactoring(_:)))
		}

		main.add(submenu: Strings.run.menu) { m in
			m.item(Strings.run.runFile, #selector(DocumentWindow.runFile(_:)), "r", .control)
			m.item(Strings.run.runTests, #selector(DocumentWindow.runTests(_:)), "u")
			m.item(Strings.profile.menu, #selector(DocumentWindow.profileFile(_:)))
			m.add(submenu: Strings.panel.tests, symbol: "checkmark.diamond") { m in
				m.item(Strings.run.testFile, #selector(DocumentWindow.runFileTests(_:)), "r", [.control, .shift])
				m.item(Strings.run.testAtCursor, #selector(DocumentWindow.runTestAtCursor(_:)))
				m.item(Strings.run.runFailed, #selector(DocumentWindow.runFailedTests(_:)))
				m.item(Strings.coverage.run, #selector(DocumentWindow.runTestsWithCoverage(_:)))
				m.item(Strings.coverage.hide, #selector(DocumentWindow.hideCoverage(_:)))
			}
			m.item(Strings.run.runAgain, #selector(DocumentWindow.runAgain(_:)), "r", [.control, .option])
			let configurations = m.item(Strings.runConfiguration.menu, nil)
			configurations.representedObject = MenuIcons.Symbol(name: "slider.horizontal.3")
			let configurationsMenu = RunConfigurationsMenu()
			configurationsMenu.delegate = configurationsMenu
			configurations.submenu = configurationsMenu
			m.addItem(.separator())
			m.item(Strings.debug.file, #selector(DocumentWindow.debugFile(_:)), "d", .control)
			m.add(submenu: Strings.menu.startDebugging, symbol: "ladybug") { m in
				m.item(Strings.debug.testFile, #selector(DocumentWindow.debugFileTests(_:)), "d", [.control, .shift])
				m.item(Strings.debug.testAtCursor, #selector(DocumentWindow.debugTestAtCursor(_:)))
				m.item(Strings.debug.withArguments, #selector(DocumentWindow.debugWithArguments(_:)))
				m.item(Strings.debug.inBrowser, #selector(DocumentWindow.debugInBrowser(_:)))
				m.item(Strings.debug.listen, #selector(DocumentWindow.debugListen(_:)))
				m.item(Strings.xdebug.menu, #selector(DocumentWindow.showXdebugCheck(_:)))
			}
			m.addItem(.separator())
			m.add(submenu: Strings.menu.stepping, symbol: "arrow.uturn.forward") { m in
				m.item(Strings.debug.resume, #selector(DocumentWindow.debugContinue(_:)), "r", [.command, .option])
				m.item(Strings.debug.pause, #selector(DocumentWindow.debugPause(_:)))
				m.item(Strings.debug.stepOver, #selector(DocumentWindow.debugStepOver(_:)), functionKeyString(NSF8FunctionKey), [])
				m.item(Strings.debug.stepInto, #selector(DocumentWindow.debugStepInto(_:)), functionKeyString(NSF7FunctionKey), [])
				m.item(Strings.debug.stepOut, #selector(DocumentWindow.debugStepOut(_:)), functionKeyString(NSF8FunctionKey), .shift)
			}
			m.item(Strings.debug.stop, #selector(DocumentWindow.debugStop(_:)), functionKeyString(NSF2FunctionKey), .command)
			m.addItem(.separator())
			m.add(submenu: Strings.menu.breakpoints, symbol: "record.circle") { m in
				m.item(Strings.debug.toggleBreakpoint, #selector(EditorView.toggleBreakpoint(_:)), functionKeyString(NSF8FunctionKey))
				m.item(Strings.debug.condition, #selector(EditorView.editBreakpointCondition(_:)))
				m.item(Strings.debug.log, #selector(EditorView.editBreakpointLog(_:)))
				m.item(Strings.debug.stopOnExceptions, #selector(DocumentWindow.debugExceptions(_:)))
			}
			m.addItem(.separator())
			let composer = m.item("Composer", nil)
			composer.representedObject = MenuIcons.Symbol(name: "shippingbox")
			let composerMenu = ComposerMenu()
			composerMenu.delegate = composerMenu
			composer.submenu = composerMenu
		}

		main.add(submenu: Strings.common.database) { m in
			m.item(Strings.database.newQuery, #selector(DocumentWindow.newSQLQuery(_:)))
			m.item(Strings.database.runStatement, #selector(DocumentWindow.runSQLStatement(_:)), "\r", .command)
			m.item(Strings.plan.title.titleCased, #selector(DocumentWindow.explainSQLStatement(_:)))
			m.item(Strings.database.stopQuery, #selector(DocumentWindow.stopSQLQuery(_:)))
			m.addItem(.separator())
			m.item(Strings.diagram.title.titleCased, #selector(DocumentWindow.showTableDiagram(_:)))
			m.item(Strings.history.menu.withEllipsis, #selector(DocumentWindow.showSQLHistory(_:)))
			m.addItem(.separator())
			m.add(submenu: Strings.migrations.title.titleCased, symbol: "square.stack.3d.up") { m in
				m.item(Strings.migrations.compare.titleCased, #selector(DocumentWindow.compareMigrations(_:)))
				m.addItem(.separator())
				m.item(Strings.migrations.detect.titleCased, #selector(DocumentWindow.detectMigrations(_:)))
				m.item(Strings.migrations.choose.titleCased.withEllipsis, #selector(DocumentWindow.chooseMigrations(_:)))
				m.item(Strings.migrations.ignore.titleCased, #selector(DocumentWindow.ignoreMigrations(_:)))
			}
		}

		main.add(submenu: "Git") { m in
			m.item(Strings.git.showChanges, #selector(DocumentWindow.showGitChanges(_:)), "k", .command)
			m.addItem(.separator())
			m.item(Strings.git.fetch, #selector(DocumentWindow.gitFetch(_:)))
			m.item(Strings.git.pull, #selector(DocumentWindow.gitPull(_:)), "t")
			m.item(Strings.git.push, #selector(DocumentWindow.gitPush(_:)), "k", [.command, .shift])
			m.item(Strings.git.pushTo.withEllipsis, #selector(DocumentWindow.gitPushTo(_:)))
			m.add(submenu: "GitHub", symbol: "arrow.triangle.pull") { m in
				m.item(Strings.pullRequests.title.withEllipsis, #selector(DocumentWindow.gitShowPullRequests(_:)))
				m.item(Strings.actions.title.withEllipsis, #selector(DocumentWindow.gitShowActions(_:)))
			}
			m.add(submenu: Strings.menu.repositoryManagement, symbol: "network") { m in
				m.item(Strings.worktrees.title.withEllipsis, #selector(DocumentWindow.gitShowWorktrees(_:)))
				m.item(Strings.remotes.title.withEllipsis, #selector(DocumentWindow.gitShowRemotes(_:)))
				m.item(Strings.server.uploadChanged.withEllipsis, #selector(DocumentWindow.gitUploadChanges(_:)))
			}
			m.addItem(.separator())
			m.item(Strings.git.newBranch.withEllipsis, #selector(DocumentWindow.gitNewBranch(_:)))
			m.addItem(.separator())
			m.add(submenu: Strings.menu.commits, symbol: "list.number") { m in
				m.item(Strings.cherryPick.title.withEllipsis, #selector(DocumentWindow.gitCherryPick(_:)))
				m.item(Strings.interactiveRebase.title.withEllipsis, #selector(DocumentWindow.gitInteractiveRebase(_:)))
			}
			m.add(submenu: Strings.stash.title, symbol: "tray.full") { m in
				m.item(Strings.stash.stashChanges.withEllipsis, #selector(DocumentWindow.gitStash(_:)))
				m.item(Strings.stash.title.withEllipsis, #selector(DocumentWindow.gitShowStashes(_:)))
			}
			m.addItem(.separator())
			m.add(submenu: Strings.menu.historyAndComparison, symbol: "clock") { m in
				m.item(Strings.git.history.withEllipsis, #selector(DocumentWindow.showGitHistory(_:)))
				m.item(Strings.git.repositoryHistory.withEllipsis, #selector(DocumentWindow.showRepositoryHistory(_:)))
				m.item(Strings.git.blame.withEllipsis, #selector(DocumentWindow.showGitBlame(_:)))
				m.item(Strings.git.annotate, #selector(AppDelegate.toggleBlameColumn(_:)), target: target)
				m.item(Strings.compare.withBranch.withEllipsis, #selector(DocumentWindow.compareWithBranch(_:)))
			}
		}

		main.add(submenu: Strings.menu.window) { m in
			m.item(Strings.menu.minimize, #selector(NSWindow.performMiniaturize(_:)), "m")
			m.item(Strings.menu.zoom, #selector(NSWindow.performZoom(_:)))
			m.addItem(.separator())
			m.item(Strings.menu.showNextTab, #selector(DocumentWindow.showNextTab(_:)), "\t", .control)
			m.item(Strings.menu.showPreviousTab, #selector(DocumentWindow.showPreviousTab(_:)), "\t", [.control, .shift])
			// The other usual shortcuts of the same commands.
			for (title, action, key, code) in [(Strings.menu.showNextTab, #selector(DocumentWindow.showNextTab(_:)), "]", kVK_ANSI_RightBracket),
			                                   (Strings.menu.showPreviousTab, #selector(DocumentWindow.showPreviousTab(_:)), "[", kVK_ANSI_LeftBracket)] {
				let item = m.item(title, action, key, [.command, .shift])
				item.isHidden = true
				item.allowsKeyEquivalentWhenHidden = true
				KeyboardLayout.bind(item, keyCode: UInt16(code))
			}
			m.addItem(.separator())
			m.item(Strings.menu.welcomeMinoride, #selector(AppDelegate.showWelcome(_:)), "1", [.command, .shift], target: target)
			m.addItem(.separator())
			m.item(Strings.menu.bringAllToFront, #selector(NSApplication.arrangeInFront(_:)))
			NSApp.windowsMenu = m // AppKit appends the window list
		}

		main.add(submenu: Strings.menu.help) { m in
			m.item(Strings.menu.minorideHelp, #selector(NSApplication.showHelp(_:)), "?")
			m.item(Strings.quickOpen.findAction.withEllipsis, #selector(DocumentWindow.findAction(_:)), "a", [.command, .shift])
			m.addItem(.separator())
			m.item(Strings.menu.reportIssue, #selector(AppDelegate.reportIssue(_:)), target: target)
			m.item(Strings.about.supportMinoride.withEllipsis, #selector(AppDelegate.showSupport(_:)), target: target)
			NSApp.helpMenu = m // AppKit adds the menu search field
		}
		return main
	}

	/// The sections of the bottom panel, then of the right one, named as there. Some keep a command of
	/// their own.
	private static func addPanels(to menu: NSMenu) {
		let own: [Int: Selector] = [
			PanelView.problemsSection: #selector(DocumentWindow.showProblems(_:)),
			PanelView.outlineSection: #selector(DocumentWindow.showOutline(_:)),
			PanelView.debugSection: #selector(DocumentWindow.showDebugger(_:)),
		]
		func add(_ sections: [PanelView.Section], _ action: (Int) -> Selector) {
			for (index, section) in sections.enumerated() {
				let item = menu.item(section.title, action(index))
				item.tag = index
				item.representedObject = MenuIcons.Symbol(name: section.symbol)
			}
		}
		add(PanelView.bottomSections) { own[$0] ?? #selector(DocumentWindow.showBottomSection(_:)) }
		let keys: [Selector: String] = [
			#selector(DocumentWindow.showDebugger(_:)): "5",
			#selector(DocumentWindow.showProblems(_:)): "6",
			#selector(DocumentWindow.showOutline(_:)): functionKeyString(NSF12FunctionKey),
		]
		for item in menu.items { item.keyEquivalent = item.action.flatMap { keys[$0] } ?? "" }
		menu.item(Strings.menu.showTodos, #selector(DocumentWindow.showTodos(_:)))
		menu.addItem(.separator())
		add(PanelView.rightSections) { _ in #selector(DocumentWindow.showRightSection(_:)) }
	}
}

/// File ▸ Open Recent, filled from NSDocumentController's recent list each time it opens.
@MainActor
final class RecentMenu: NSMenu, NSMenuDelegate {
	private weak var target: AppDelegate?

	nonisolated init(target: AppDelegate) {
		self.target = target
		super.init(title: Strings.menu.openRecent)
	}

	@available(*, unavailable)
	required nonisolated init(coder: NSCoder) { fatalError("not supported") }

	override nonisolated init(title: String) { super.init(title: title) }

	func menuNeedsUpdate(_ menu: NSMenu) {
		removeAllItems()
		for url in NSDocumentController.shared.recentDocumentURLs {
			let item = item(url.lastPathComponent, #selector(AppDelegate.openRecent(_:)), target: target)
			item.representedObject = url
			let icon = NSWorkspace.shared.icon(forFile: url.path)
			icon.size = NSSize(width: 16, height: 16)
			MenuIcons.show(icon, on: item)
		}
		if !items.isEmpty { addItem(.separator()) }
		item(Strings.menu.clearMenu, #selector(NSDocumentController.clearRecentDocuments(_:)))
	}
}

extension NSMenu {
	func add(submenu title: String, symbol: String? = nil, _ build: (NSMenu) -> Void) {
		let menu = NSMenu(title: title)
		build(menu)
		let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
		item.submenu = menu
		item.representedObject = symbol.map(MenuIcons.Symbol.init)
		addItem(item)
	}

	@discardableResult
	func item(_ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command,
	          target: AnyObject? = nil) -> NSMenuItem {
		let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
		item.keyEquivalentModifierMask = modifiers
		item.target = target
		addItem(item)
		return item
	}
}
