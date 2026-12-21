import AppKit

/// SF Symbols of menu items, by the action they send, so a command looks the same in the menu bar
/// and in every context menu. Items without an entry stay without an icon.
@MainActor
enum MenuIcons {
	static let formatCode = "text.alignleft"
	static let fetch = "arrow.down.circle.dotted"

	static let symbols: [String: String] = [
		// Application and File
		"showAbout:": "info.circle", "showSettings:": "gearshape",
		"newDocument:": "doc.badge.plus", "newFile:": "doc.badge.plus", "newFolder:": "folder.badge.plus",
		"openDocument:": "folder", "cloneRepository:": "square.and.arrow.down.on.square",
		"performClose:": "xmark", "reopenClosedTab:": "arrow.uturn.backward.square",
		"saveDocument:": "square.and.arrow.down", "saveDocumentAs:": "square.and.arrow.down.on.square",
		"showLocalHistory:": "clock.arrow.circlepath", "showDeletedFiles:": "trash.slash",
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
		"searchEverywhere:": "magnifyingglass", "goToSymbol:": "number", "jumpToDefinition:": "arrow.right.to.line",
		"jumpToImplementation:": "arrow.down.right", "findUsages:": "scope", "goToLine:": "arrow.right",
		"showProblems:": "exclamationmark.triangle", "toggleBookmark:": "bookmark", "showBookmarks:": "bookmark.fill",
		"showOutline:": "list.bullet.indent", "showTodos:": "checklist", "analyzeProject:": "stethoscope",
		// Refactor
		"showQuickActions:": "lightbulb", "renameSymbol:": "pencil",
		// Run and Docker
		"runFile:": "play", "runTests:": "checkmark.diamond", "runFileTests:": "checkmark.diamond",
		"runAgain:": "arrow.counterclockwise", "debugFile:": "ladybug", "debugFileTests:": "ladybug",
		"debugTestAtCursor:": "ladybug", "debugListen:": "antenna.radiowaves.left.and.right",
		"debugContinue:": "forward", "debugPause:": "pause", "debugStepOver:": "arrow.uturn.forward",
		"debugStepInto:": "arrow.down.to.line", "debugStepOut:": "arrow.up.to.line", "debugStop:": "stop",
		"toggleBreakpoint:": "record.circle", "showDocker:": "shippingbox",
		"up:": "arrow.up.circle", "startContainers:": "play", "stopClicked:": "stop",
		"restartClicked:": "arrow.clockwise", "buildServices:": "hammer", "logs:": "doc.plaintext",
		"shell:": "terminal", "remove:": "trash",
		// Database and server
		"newSQLQuery:": "plus.rectangle", "runSQLStatement:": "play", "stopSQLQuery:": "stop",
		"showSQLHistory:": "clock.arrow.circlepath", "showData:": "tablecells", "copyName:": "doc.on.doc",
		"copyValue:": "doc.on.doc", "copyRows:": "doc.on.doc", "setNull:": "nosign", "insertRow:": "plus",
		"deleteRows:": "minus", "discardChanges:": "arrow.uturn.backward", "exportResult:": "square.and.arrow.up",
		"sync:": "arrow.triangle.2.circlepath", "compare:": "doc.on.doc", "download:": "arrow.down.doc",
		"upload:": "arrow.up.doc", "copyPath:": "doc.on.clipboard", "copyRelativePath:": "doc.on.clipboard",
		// Git
		"showGitChanges:": "checklist", "gitFetch:": fetch, "gitPull:": "arrow.down.to.line",
		"gitPush:": "arrow.up.to.line", "gitPushTo:": "arrow.up.forward", "gitShowRemotes:": "network",
		"gitNewBranch:": "arrow.triangle.branch", "newBranch:": "arrow.triangle.branch",
		"gitCherryPick:": "arrow.turn.down.right", "gitInteractiveRebase:": "list.number",
		"gitStash:": "tray.and.arrow.down", "gitShowStashes:": "tray.full",
		"showGitHistory:": "clock", "showRepositoryHistory:": "clock.arrow.circlepath",
		"showGitBlame:": "person.text.rectangle", "compareWithBranch:": "arrow.left.arrow.right",
		"mergeBranch:": "arrow.triangle.merge", "rebaseBranch:": "arrow.triangle.pull", "deleteBranch:": "trash",
		"abortMerge:": "xmark.circle", "abortRebase:": "xmark.circle", "abortCherryPick:": "xmark.circle",
		"continueRebase:": "forward", "skipRebase:": "forward.end",
		"showDiffItem:": "plus.forwardslash.minus", "openFileItem:": "doc", "stageItem:": "plus.square",
		"unstageItem:": "minus.square", "discard:": "arrow.uturn.backward", "resolveConflictItem:": "arrow.triangle.merge",
		// Project tree and file tabs
		"openInSplit:": "rectangle.split.2x1", "rename:": "pencil", "moveToTrash:": "trash",
		"findInFolder:": "magnifyingglass", "showInFinder:": "folder",
		"closeTab:": "xmark", "closeOthers:": "xmark.square", "closeSaved:": "xmark.circle",
	]

	/// Icons of the items of `menu` and its submenus. A submenu of one command (branches to merge)
	/// shows the icon on its parent only.
	static func apply(to menu: NSMenu) {
		for item in menu.items {
			if let submenu = item.submenu {
				let actions = Set(submenu.items.compactMap(\.action))
				if actions.count == 1, let symbol = symbol(for: actions.first) {
					item.image = NSImage.symbol(symbol, nil)
					continue
				}
				apply(to: submenu)
			} else if let symbol = symbol(for: item.action) {
				item.image = NSImage.symbol(symbol, nil)
			}
		}
	}

	private static func symbol(for action: Selector?) -> String? {
		action.flatMap { symbols[NSStringFromSelector($0)] }
	}
}
