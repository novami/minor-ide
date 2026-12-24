import AppKit

/// Extend and Shrink Selection by the structure of the code.
extension EditorView {
	@objc public func extendSelection(_ sender: Any?) {
		let finder = StructuralSelection(rope: rope, language: language, highlighter: highlighter)
		let old = selections
		let new = old.map { selection in
			let range = finder.larger(than: selection.range)
			return Selection(anchor: range.lowerBound, head: range.upperBound)
		}
		guard new != old else { return NSSound.beep() }
		if selectionSteps.last?.to != old || selectionSteps.last?.version != document.version { selectionSteps = [] }
		selectionSteps.append((old, new, document.version))
		// The caret may be far from where the selection started, the text stays where it is.
		setSelections(new, scrolls: false)
	}

	/// Back through what Extend Selection selected.
	@objc public func shrinkSelection(_ sender: Any?) {
		guard let step = selectionSteps.last, step.to == selections, step.version == document.version else { return NSSound.beep() }
		selectionSteps.removeLast()
		setSelections(step.from, scrolls: false)
	}
}
