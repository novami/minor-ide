import AppKit

/// SF Symbols of menu items, by the action they send, so a command looks the same in the menu bar
/// and in every context menu. Items without an entry stay without an icon.
@MainActor
enum MenuIcons {
	static let formatCode = "wand.and.sparkles"
	/// Not an SF Symbol: the arrow of Pull with a dashed shaft, which has none.
	static let fetch = "fetch.dashed"

	static let symbols: [String: String] = [
		// Application and File
		"showAbout:": "info.circle", "showSettings:": "gearshape",
		"newDocument:": "doc.badge.plus", "newFile:": "doc.badge.plus", "newFolder:": "folder.badge.plus",
		"openDocument:": "folder", "cloneRepository:": "square.and.arrow.down.on.square",
		"performClose:": "xmark", "reopenClosedTab:": "arrow.uturn.backward.square",
		"saveDocument:": "square.and.arrow.down", "saveDocumentAs:": "square.and.arrow.down.on.square",
		"showLocalHistory:": "clock.arrow.circlepath", "showProjectHistory:": "clock.arrow.circlepath", "showDeletedFiles:": "trash.slash",
		"compareWithFile:": "doc.on.doc", "compareFolders:": "folder.badge.questionmark",
		"showToolchains:": "wrench.and.screwdriver", "toggleProjectTrust:": "checkmark.shield",
		// Edit and editor
		"undo:": "arrow.uturn.backward", "redo:": "arrow.uturn.forward", "cut:": "scissors", "copy:": "doc.on.doc",
		"paste:": "doc.on.clipboard", "selectAll:": "selection.pin.in.out", "duplicateLines:": "plus.square.on.square",
		"moveLinesUp:": "arrow.up", "moveLinesDown:": "arrow.down", "toggleComment:": "text.bubble",
		"showDocumentation:": "book", "showFind:": "magnifyingglass", "findInProject:": "doc.text.magnifyingglass",
		"formatCode:": formatCode, "lookUpSelection:": "character.book.closed",
		// View and Navigate
		"toggleSidebar:": "sidebar.left", "toggleRightPanel:": "sidebar.right",
		"toggleBottomPanel:": "rectangle.bottomthird.inset.filled", "newTerminalTab:": "terminal",
		"splitEditorSideBySide:": "rectangle.split.2x1", "splitEditorTopAndBottom:": "rectangle.split.1x2",
		"navigateBack:": "chevron.left", "navigateForward:": "chevron.right", "showRecentFiles:": "clock",
		"searchEverywhere:": "magnifyingglass", "goToSymbol:": "number", "showNetteServices:": "shippingbox", "jumpToDefinition:": "arrow.right.to.line",
		"jumpToImplementation:": "arrow.down.right", "findUsages:": "scope", "goToLine:": "arrow.right",
		"showProblems:": "exclamationmark.triangle", "toggleBookmark:": "bookmark",
		"showOutline:": "list.bullet.indent", "showCallHierarchy:": "arrow.left.arrow.right", "showTodos:": "checklist", "analyzeProject:": "stethoscope", "analyzeGoProject:": "stethoscope",
		"editCodeTemplates:": "text.badge.plus",
		// Refactor
		"showQuickActions:": "lightbulb", "renameSymbol:": "pencil", "undoRefactoring:": "arrow.uturn.backward", "redoRefactoring:": "arrow.uturn.forward",
		// Run and Docker
		"runFile:": "play", "runTests:": "checkmark.diamond", "runFileTests:": "checkmark.diamond", "runTestAtCursor:": "play.circle", "runFailedTests:": "arrow.clockwise.circle", "runTestsWithCoverage:": "chart.bar", "hideCoverage:": "eye.slash", "profileFile:": "gauge.with.needle",
		"runAgain:": "arrow.counterclockwise", "runConfiguration:": "play", "debugConfiguration:": "ladybug", "debugFile:": "ladybug", "debugFileTests:": "ladybug",
		"debugTestAtCursor:": "ladybug", "debugInBrowser:": "globe", "debugListen:": "antenna.radiowaves.left.and.right",
		"debugContinue:": "forward", "debugPause:": "pause", "debugStepOver:": "arrow.uturn.forward",
		"debugStepInto:": "arrow.down.to.line", "debugStepOut:": "arrow.up.to.line", "debugStop:": "stop",
		"toggleBreakpoint:": "record.circle", "debugExceptions:": "exclamationmark.octagon",
		"up:": "arrow.up.circle", "startContainers:": "play", "stopClicked:": "stop",
		"restartClicked:": "arrow.clockwise", "buildServices:": "hammer", "logs:": "doc.plaintext",
		"shell:": "terminal", "remove:": "trash",
		// Database and server
		"newSQLQuery:": "plus.rectangle", "runSQLStatement:": "play", "stopSQLQuery:": "stop", "explainSQLStatement:": "list.bullet.indent",
		"showSQLHistory:": "clock.arrow.circlepath", "showTableDiagram:": "point.3.connected.trianglepath.dotted", "showData:": "tablecells", "copyName:": "doc.on.doc",
		"copyValue:": "doc.on.doc", "copyRows:": "doc.on.doc", "setNull:": "nosign", "insertRow:": "plus",
		"deleteRows:": "minus", "discardChanges:": "arrow.uturn.backward", "exportResult:": "square.and.arrow.up",
		"sync:": "arrow.triangle.2.circlepath", "compare:": "doc.on.doc", "download:": "arrow.down.doc",
		"upload:": "arrow.up.doc", "uploadToServer:": "arrow.up.doc", "uploadItems:": "arrow.up.doc", "gitUploadChanges:": "arrow.up.doc", "editOnServer:": "square.and.pencil", "copyPath:": "doc.on.clipboard", "copyRelativePath:": "doc.on.clipboard",
		// Git
		"showGitChanges:": "checklist", "addToGit:": "plus.circle", "gitFetch:": fetch, "fetch:": fetch, "gitPull:": "arrow.down.to.line",
		"gitPush:": "arrow.up.to.line", "gitPushTo:": "arrow.up.forward", "gitShowRemotes:": "network", "gitShowPullRequests:": "arrow.triangle.pull", "gitShowActions:": "gearshape.2", "gitShowWorktrees:": "square.stack.3d.up",
		"gitNewBranch:": "arrow.triangle.branch", "newBranch:": "arrow.triangle.branch",
		"gitCherryPick:": "arrow.turn.down.right", "gitInteractiveRebase:": "list.number",
		"gitStash:": "tray.and.arrow.down", "gitShowStashes:": "tray.full",
		"showGitHistory:": "clock", "showRepositoryHistory:": "clock.arrow.circlepath",
		"showGitBlame:": "person.text.rectangle", "compareWithBranch:": "arrow.left.arrow.right",
		"mergeBranch:": "arrow.triangle.merge", "rebaseBranch:": "arrow.triangle.pull", "deleteBranch:": "trash",
		"pickLocal:": "checkmark.circle", "pickRemote:": "checkmark.circle", "pullBranch:": "arrow.down.to.line",
		"renameBranch:": "pencil", "copyBranchName:": "doc.on.doc", "pull:": "arrow.down.to.line", "push:": "arrow.up.to.line",
		"abortMerge:": "xmark.circle", "abortRebase:": "xmark.circle", "abortCherryPick:": "xmark.circle",
		"continueRebase:": "forward", "skipRebase:": "forward.end",
		"showDiffItem:": "plus.forwardslash.minus", "openFileItem:": "doc", "stageItem:": "plus.square",
		"unstageItem:": "minus.square", "discard:": "arrow.uturn.backward", "resolveConflictItem:": "arrow.triangle.merge",
		// Commands of the menu bar only
		"toggleSecureKeyboardEntry:": "lock", "hide:": "eye.slash", "hideOtherApplications:": "eye.slash", "unhideAllApplications:": "eye",
		"terminate:": "power", "quitTogglingKeepWindows:": "power", "openQuickly:": "doc.text.magnifyingglass", "clearRecentDocuments:": "xmark.circle",
		"pasteFromHistory:": "list.clipboard", "extendSelection:": "arrow.up.left.and.arrow.down.right", "shrinkSelection:": "arrow.down.right.and.arrow.up.left",
		"selectNextOccurrence:": "text.cursor", "selectAllOccurrences:": "text.cursor", "showFindAndReplace:": "arrow.left.arrow.right",
		"findNextMatch:": "chevron.down", "findPreviousMatch:": "chevron.up", "useSelectionForFind:": "text.magnifyingglass",
		"useSelectionForReplace:": "text.magnifyingglass", "centerSelectionInVisibleArea:": "scope",
		"showCompletions:": "text.append", "surroundWith:": "curlybraces", "showParameterInfo:": "function", "setUpPHPFormatter:": "gearshape",
		"convertIndentation:": "arrow.left.arrow.right", "analyzeScripts:": "stethoscope",
		"closeEditorSplit:": "rectangle", "showMarkdownPreview:": "doc.richtext", "toggleWrapLines:": "text.justify.left", "toggleInlayHints:": "info.bubble",
		"fold:": "chevron.right", "unfold:": "chevron.down", "foldAll:": "chevron.right.2", "unfoldAll:": "chevron.down.2",
		"runToolbarCustomizationPalette:": "slider.horizontal.3", "toggleFullScreen:": "arrow.up.left.and.arrow.down.right",
		"jumpToTypeDefinition:": "t.square", "jumpToCounterpart:": "arrow.left.arrow.right", "jumpToTest:": "checkmark.diamond",
		"nextProblem:": "chevron.down", "previousProblem:": "chevron.up", "nextBookmark:": "chevron.down", "previousBookmark:": "chevron.up",
		"showTypeHierarchy:": "point.3.connected.trianglepath.dotted",
		"moveClass:": "folder", "changeSignature:": "function", "extractMethod:": "arrow.up.right.square", "extractVariable:": "arrow.up.right.square",
		"extractConstant:": "arrow.up.right.square", "extractProperty:": "arrow.up.right.square", "extractParameter:": "arrow.up.right.square",
		"inlineSymbol:": "arrow.down.left.square", "safeDelete:": "trash",
		"debugWithArguments:": "ladybug", "showXdebugCheck:": "stethoscope", "editBreakpointCondition:": "questionmark.circle", "editBreakpointLog:": "text.bubble",
		"compareMigrations:": "arrow.left.arrow.right", "detectMigrations:": "magnifyingglass", "chooseMigrations:": "folder", "ignoreMigrations:": "nosign",
		"toggleBlameColumn:": "person.text.rectangle",
		"performMiniaturize:": "minus", "performZoom:": "plus", "showNextTab:": "chevron.right", "showPreviousTab:": "chevron.left",
		"showWelcome:": "hand.wave", "arrangeInFront:": "square.2.layers.3d.top.filled",
		"showHelp:": "questionmark.circle", "findAction:": "command", "reportIssue:": "exclamationmark.bubble", "showSupport:": "heart",
		// Project tree and file tabs
		"openInSplit:": "rectangle.split.2x1", "rename:": "pencil", "move:": "folder", "moveToTrash:": "trash",
		"findInFolder:": "magnifyingglass", "excludeFromSearch:": "eye.slash", "includeInSearch:": "eye", "showInFinder:": "folder",
		"closeTab:": "xmark", "closeOthers:": "xmark.square", "closeSaved:": "xmark.circle",
	]

	/// The icon of an item whose action does not tell it.
	struct Symbol {
		let name: String
	}

	/// Icons of the menu bar take 4 MB, so they are made when it is used for the first time.
	static func applyWhenOpened(_ menu: NSMenu) {
		Opening.shared.menu = menu
		// Whichever of them the system reports.
		for opened in [menu] + menu.items.compactMap(\.submenu) {
			NotificationCenter.default.addObserver(Opening.shared, selector: #selector(Opening.began(_:)),
			                                       name: NSMenu.didBeginTrackingNotification, object: opened)
		}
	}

	private final class Opening: NSObject {
		static let shared = Opening()
		weak var menu: NSMenu?

		@objc func began(_ notification: Notification) {
			guard let menu else { return }
			for opened in [menu] + menu.items.compactMap(\.submenu) {
				NotificationCenter.default.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: opened)
			}
			apply(to: menu)
		}
	}

	/// Icons of the items of `menu` and its submenus. A submenu of one command (branches to merge)
	/// shows the icon on its parent only.
	static func apply(to menu: NSMenu) {
		for item in menu.items {
			if let submenu = item.submenu {
				if let own = (item.representedObject as? Symbol)?.name { show(image(own), on: item) }
				let actions = Set(submenu.items.compactMap(\.action))
				if actions.count == 1, let symbol = symbol(for: actions.first) {
					show(image(symbol), on: item)
					continue
				}
				apply(to: submenu)
			} else if let symbol = symbol(for: item.action) ?? (item.representedObject as? Symbol)?.name {
				show(image(symbol), on: item)
			}
		}
	}

	/// macOS 27 hides the images of menu items unless told otherwise. The SDK of the released build does not know the property.
	static func show(_ image: NSImage?, on item: NSMenuItem) {
		item.image = image
		if item.responds(to: Selector(("setPreferredImageVisibility:"))) { item.setValue(1, forKey: "preferredImageVisibility") }
	}

	/// The image of an entry of `symbols`.
	static func image(_ name: String) -> NSImage {
		name == fetch ? dashedArrow : NSImage.symbol(name, nil)
	}

	private static let dashedArrow: NSImage = {
		let image = NSImage(size: NSSize(width: 12, height: 14), flipped: true) { _ in
			func stroke(_ points: [NSPoint], dashed: Bool = false) {
				let path = NSBezierPath()
				path.move(to: points[0])
				points.dropFirst().forEach(path.line(to:))
				path.lineWidth = 1.3
				path.lineCapStyle = .round
				path.lineJoinStyle = .round
				if dashed {
					path.lineCapStyle = .butt
					path.setLineDash([1.7, 1.6], count: 2, phase: 0)
				}
				path.stroke()
			}
			NSColor.black.setStroke()
			stroke([NSPoint(x: 6, y: 0), NSPoint(x: 6, y: 9)], dashed: true)
			stroke([NSPoint(x: 2.2, y: 5.8), NSPoint(x: 6, y: 9.6), NSPoint(x: 9.8, y: 5.8)])
			stroke([NSPoint(x: 1.5, y: 12.8), NSPoint(x: 10.5, y: 12.8)])
			return true
		}
		image.isTemplate = true
		return image
	}()

	private static func symbol(for action: Selector?) -> String? {
		action.flatMap { symbols[NSStringFromSelector($0)] }
	}
}
