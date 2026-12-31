import AppKit

/// The text of one file shared by its editors (split view): rope, undo history, anchors,
/// colouring and format. Selections, folds and scrolling belong to each `EditorView`.
@MainActor
public final class TextDocument {
	public private(set) var rope: Rope
	public internal(set) var history = EditHistory()
	/// Positions that follow edits, undo and redo included.
	public var anchors = AnchorSet()
	/// Whether a debugger takes breakpoints in this file (EditorBreakpoints.swift).
	public var allowsBreakpoints = false
	/// Called after the user adds or removes a breakpoint.
	public var onBreakpointChange: (() -> Void)?
	var breakpointMarks: [(anchor: AnchorID, condition: String, log: String)] = []
	var executionAnchor: AnchorID?
	/// Bookmarks held in `anchors` (EditorBookmarks.swift).
	var bookmarkAnchors: [AnchorID] = []
	/// Called after the user adds or removes a bookmark. Set where the file takes bookmarks.
	public var onBookmarkChange: (() -> Void)?
	/// Problems from the language server or the syntax check, held in `anchors` (EditorDiagnostics.swift).
	var diagnosticMarks: [DiagnosticMark] = []
	var diagnosticCache: (version: Int, items: [EditorDiagnostic])?
	var diagnosticsShown = false
	/// What the project reports about PHP code without syntax errors.
	var phpInspection: (@Sendable (PHPSyntaxTree) -> [PHPInspection])?
	/// Finds services that the container of the application cannot give.
	var serviceInspection: (@Sendable (PHPSyntaxTree) async -> [PHPInspection])?
	/// Finds names in SQL strings that the database does not know. Ranges are those of the document.
	var sqlInspection: (([EmbeddedSQL]) async -> [SQLCheck.Problem])?
	/// The same for the statements of an SQL or Go file.
	var sqlFileInspection: ((Rope) async -> [SQLCheck.Problem])?
	/// The same for the classes a NEON file names.
	var neonInspection: (@Sendable ([UInt8]) -> [PHPInspection])?
	/// The same for the links a Latte template writes.
	var latteInspection: (@Sendable ([UInt8]) async -> [PHPInspection])?
	/// What a YAML or JSON file is compared with, by its place.
	var dataCheck: DataCheck? {
		didSet { scheduleSyntaxCheck() }
	}
	var syntaxCheck: Task<Void, Never>?
	/// Semantic tokens by line, empty when there are none (SemanticTokens.swift).
	var semanticLines: [[Token]] = []
	/// Hints in the text, sorted by offset (InlayHints.swift).
	var inlayHints: [InlayHint] = []
	/// Columns the hints of the widest line take.
	var widestHints = 0
	/// Finds the hints of PHP code without syntax errors.
	var phpHints: (@Sendable (PHPSyntaxTree) -> [InlayHint])?
	/// Called once after every text change, whichever view made it (dirty tracking).
	public var onChange: (() -> Void)?
	/// After an undo or a redo.
	public var onHistoryMove: (() -> Void)?
	/// Increases with every text change (language server document versions).
	public private(set) var version = 0
	/// Called after every text change with the change (ranges in the text before it), the new
	/// text and its version. One owner: the language server session of the file's project.
	public var onTextEdit: ((ChangeSet, Rope, Int) -> Void)?
	/// Shown but not editable (files too large to edit safely). Editors refuse every change.
	public var isReadOnly = false
	/// Large or minified file (simplified mode): no colouring and no soft wrapping.
	public var isSimplified = false {
		didSet { if isSimplified != oldValue { for view in views { view.wrapSettingsChanged() } } }
	}

	/// Indentation and tab display. The buffer always uses "\n". Line endings and charset
	/// apply when saving.
	public var format = FormatSettings() {
		didSet {
			if format.tabWidth != oldValue.tabWidth {
				for view in views { view.tabWidthDidChange() }
				measureWidth()
			} else if format.maxLineLength != oldValue.maxLineLength {
				for view in views { view.wrapSettingsChanged() }
			}
		}
	}

	/// Language of the document: colouring, comments, brackets, nil for plain text.
	public var language: SyntaxLanguage? {
		didSet {
			highlighter = language.map { SyntaxHighlighter(lexer: $0.lexer, lineCount: rope.lineCount) }
			languageDidChange(from: oldValue)
			for view in views { view.languageDidChange() }
		}
	}
	public var highlighter: SyntaxHighlighter? {
		didSet {
			for view in views { view.needsDisplay = true }
			scheduleBackgroundHighlight()
		}
	}
	private var backgroundHighlightRunning = false

	private struct WeakView { weak var view: EditorView? }
	private var viewRefs: [WeakView] = []
	/// Editors showing this document, in the order they were attached.
	public var views: [EditorView] { viewRefs.compactMap(\.view) }
	/// The editor in the key window, else the first one.
	public var frontView: EditorView? {
		let views = views
		return views.first { $0.window?.isKeyWindow == true } ?? views.first
	}

	public init(text: String) {
		rope = Rope(text)
		measureWidth()
	}

	/// Replaces the text of a document no editor shows (rewriting a file that is not open).
	func setText(_ new: Rope) {
		precondition(views.isEmpty, "use an editor to change a shown document")
		let whole = ChangeSet([(0..<rope.byteCount, new.string)])
		rope = new
		semanticLines = []
		version += 1
		onTextEdit?(whole, rope, version)
		scheduleSyntaxCheck(after: .milliseconds(500))
	}

	/// Columns of the widest line (horizontal scrolling). Edits widen it at once. Narrowing
	/// waits for a full measure off the main thread after a pause in editing.
	public private(set) var maxColumns = 0
	private var widthGeneration = 0
	/// One waiting measure at a time. Edits only move its due time (typing must stay cheap).
	private var widthDue: ContinuousClock.Instant = .now
	private var widthWaiting = false

	func measureWidth(after delay: Duration = .zero) {
		widthGeneration += 1
		widthDue = .now + delay
		guard !widthWaiting else { return }
		widthWaiting = true
		Task { [weak self] in
			while let due = self?.widthDue, due > .now { try? await Task.sleep(until: due) }
			guard let self else { return }
			widthWaiting = false
			let generation = widthGeneration, rope = rope, tabWidth = format.tabWidth
			let columns = await Task.detached(priority: .utility) { rope.maxColumns(tabWidth: tabWidth) }.value
			guard widthGeneration == generation else { return } // edited meanwhile: measured again later
			setMaxColumns(columns)
		}
	}

	private func setMaxColumns(_ columns: Int) {
		guard columns != maxColumns else { return }
		maxColumns = columns
		for view in views {
			view.updateSize()
			view.companion?.updateSize()
		}
	}

	func attach(_ view: EditorView) {
		viewRefs.removeAll { $0.view == nil || $0.view === view }
		viewRefs.append(WeakView(view: view))
	}

	/// Stops `view` from following edits (a closed split pane).
	public func detach(_ view: EditorView) {
		viewRefs.removeAll { $0.view == nil || $0.view === view }
		if checksSyntax && hasDiagnostics { postSyntaxCheckChange() }
	}

	/// Lines touched by an edit, measured before it. Every view repaints from it.
	struct Edit {
		var firstLine: Int
		var lastLine: Int
		var oldLines: Int
		/// No line breaks removed or inserted: every line keeps its number.
		var sameLines: Bool
		var editedLines: [Int]
		var newLastLine = 0
		var syntaxDirty: ClosedRange<Int>?
	}

	/// Applies an edit made in `source`. The source gets `selectionsAfter`, other views map
	/// their selections through the change.
	func apply(_ changes: ChangeSet, from source: EditorView, selectionsAfter: (ChangeSet) -> SelectionSet) {
		guard let firstChange = changes.changes.first, let lastChange = changes.changes.last else { return }
		let lastLine = rope.line(containing: lastChange.range.upperBound)
		let sameLines = changes.changes.allSatisfy { c in
			!c.text.contains(0x0A) && rope.line(containing: c.range.lowerBound) == rope.line(containing: c.range.upperBound)
		}
		var edit = Edit(firstLine: rope.line(containing: firstChange.range.lowerBound), lastLine: lastLine,
		                oldLines: rope.lineCount, sameLines: sameLines,
		                editedLines: sameLines ? changes.changes.map { rope.line(containing: $0.range.lowerBound) } : [])
		let editors = views
		for view in editors { view.willEdit() }

		let old = semanticLines.isEmpty ? nil : rope
		changes.apply(to: &rope)
		anchors.apply(changes)
		moveInlayHints(changes)
		edit.newLastLine = lastLine + rope.lineCount - edit.oldLines
		if let old { moveSemanticTokens(changes, old: old, firstLine: edit.firstLine, oldLastLine: lastLine, newLastLine: edit.newLastLine) }
		edit.syntaxDirty = highlighter?.edit(firstLine: edit.firstLine, oldLastLine: lastLine, newLastLine: edit.newLastLine, in: rope)
		let edited = rope.maxColumns(tabWidth: format.tabWidth, lines: edit.firstLine...edit.newLastLine)
		if edited > maxColumns { setMaxColumns(edited) }
		measureWidth(after: .seconds(1))

		for view in editors where view !== source {
			view.didEdit(changes, edit, selections: view.selections.mapped(through: changes), isSource: false)
		}
		source.didEdit(changes, edit, selections: selectionsAfter(changes), isSource: true)
		version += 1
		onTextEdit?(changes, rope, version)
		onChange?()
		scheduleSyntaxCheck(after: .milliseconds(500))
		if gitBase != nil { scheduleGitDiff(delay: .milliseconds(200)) }
		moveCoverage(edit)
		moveTestPoints(edit)
		// Marks move with their lines.
		if rope.lineCount != edit.oldLines, !breakpointMarks.isEmpty || executionAnchor != nil || !bookmarkAnchors.isEmpty {
			for view in editors { view.gutter?.needsDisplay = true }
		}
		if !diagnosticMarks.isEmpty, rope.lineCount != edit.oldLines { for view in editors { view.diagnosticStrip?.needsDisplay = true } }
		if let highlighter, highlighter.validUpTo < rope.lineCount - 1 { scheduleBackgroundHighlight(delay: .milliseconds(300)) }
	}

	/// Lexes the rest of the file off the main thread after an edit stopped short of it.
	func scheduleBackgroundHighlight(delay: Duration = .zero) {
		guard let highlighter, !backgroundHighlightRunning, highlighter.backgroundJob(rope: rope) != nil else { return }
		backgroundHighlightRunning = true
		Task { [weak self] in
			if delay > .zero { try? await Task.sleep(for: delay) }
			guard let self, let job = highlighter.backgroundJob(rope: rope) else {
				self?.backgroundHighlightRunning = false
				return
			}
			let states = await Task.detached(priority: .utility) { SyntaxHighlighter.lexStates(job) }.value
			backgroundHighlightRunning = false
			guard self.highlighter === highlighter else { return }
			if !highlighter.finishBackgroundJob(job, states: states) { scheduleBackgroundHighlight(delay: .milliseconds(300)) }
		}
	}

	/// Lines the last tests with coverage ran (true) or left out, by 0-based line.
	public var coverage: [Int: Bool] = [:] {
		didSet {
			guard coverage != oldValue else { return }
			for view in views { view.gutter?.needsDisplay = true }
		}
	}

	// MARK: Tests

	/// Finds the tests of the text, set for a test file.
	public var testFinder: (@Sendable ([UInt8]) -> [TestPoint])? {
		didSet { scheduleTestSearch(after: .zero) }
	}
	/// Lines that start a test, looked for shortly after edits. A click on their mark runs it.
	public internal(set) var testPoints: [TestPoint] = [] {
		didSet {
			guard testPoints != oldValue else { return }
			for view in views { view.gutter?.needsDisplay = true }
		}
	}
	var testSearch: Task<Void, Never>?

	// MARK: Git changes

	/// Lines of the file at Git HEAD, nil hides the change gutter (no repository, untracked
	/// file, Restricted Mode).
	public var gitBase: [Substring]? {
		didSet {
			if gitBase == nil { gitChanges = [] } else { newFileKind = nil }
			gitKindChanged()
			scheduleGitDiff(delay: .zero)
		}
	}

	/// Changed lines against `gitBase`, recomputed off the main thread shortly after edits.
	public private(set) var gitChanges: [LineChange] = []

	/// A file HEAD does not have: `.untracked` or `.added`, nil for an ignored one and outside a repository.
	public var newFileKind: GitChange.Kind? {
		didSet { gitKindChanged() }
	}

	/// How the text differs from the last commit, unsaved changes included.
	public var gitKind: GitChange.Kind? { gitChanges.isEmpty ? newFileKind : .modified }
	public var onGitKindChange: (() -> Void)?
	private var knownGitKind: GitChange.Kind?

	private func gitKindChanged() {
		guard gitKind != knownGitKind else { return }
		knownGitKind = gitKind
		onGitKindChange?()
	}

	/// Who last changed each line of `gitBase` (blame of HEAD), for the inline blame. Empty hides it.
	public var blame: [GitBlameLine] = [] {
		didSet { for view in views { view.refreshAnnotateColumn() } }
	}
	private var gitGeneration = 0

	private func scheduleGitDiff(delay: Duration) {
		gitGeneration += 1
		let generation = gitGeneration
		guard let base = gitBase else { return views.forEach { $0.gutter?.needsDisplay = true } }
		Task { [weak self] in
			if delay > .zero { try? await Task.sleep(for: delay) }
			guard let self, generation == gitGeneration else { return }
			let rope = rope
			let changes = await Task.detached(priority: .utility) {
				LineChanges.compute(base: base, current: LineChanges.lines(rope.string))
			}.value
			guard generation == gitGeneration else { return }
			gitChanges = changes
			gitKindChanged()
			for view in views { view.gutter?.needsDisplay = true }
		}
	}
}
