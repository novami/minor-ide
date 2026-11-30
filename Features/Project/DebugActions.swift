import AppKit

/// The debugging commands of the Run menu.
extension DocumentWindow {
	@objc func debugFile(_ sender: Any?) { debug(tests: false) }
	@objc func debugFileTests(_ sender: Any?) { debug(tests: true) }
	@objc func debugContinue(_ sender: Any?) { project?.debugger.step(.resume) }
	@objc func debugPause(_ sender: Any?) { project?.debugger.pause() }
	@objc func debugStepOver(_ sender: Any?) { project?.debugger.step(.over) }
	@objc func debugStepInto(_ sender: Any?) { project?.debugger.step(.into) }
	@objc func debugStepOut(_ sender: Any?) { project?.debugger.step(.out) }
	@objc func debugStop(_ sender: Any?) { project?.debugger.stop() }

	/// Whether a debugging item applies; nil for other actions.
	func validateDebugItem(_ action: Selector?) -> Bool? {
		let state = project?.debugger.state ?? .idle
		let isPaused = if case .paused = state { true } else { false }
		switch action {
		case #selector(debugFile(_:)): return debugTarget(tests: false) != nil
		case #selector(debugFileTests(_:)): return debugTarget(tests: true) != nil
		case #selector(debugContinue(_:)), #selector(debugStepOver(_:)), #selector(debugStepInto(_:)),
		     #selector(debugStepOut(_:)):
			return isPaused
		case #selector(debugPause(_:)): return state == .running
		case #selector(debugStop(_:)): return state != .idle
		default: return nil
		}
	}

	private func debugTarget(tests: Bool) -> DebugTarget? {
		guard let project, project.isTrusted, let url = document.url, project.contains(url) else { return nil }
		return DebugTarget(file: url, tests: tests)
	}

	private func debug(tests: Bool) {
		guard let project, let target = debugTarget(tests: tests), saveBeforeRun(project) else { return }
		showDebugger()
		project.debugger.start(target)
	}
}
