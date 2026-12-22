nonisolated extension StringProtocol {
	/// The lines without their breaks, empty ones too. `split(separator: "\n")` does not cut at
	/// CRLF, which is one `Character`, so text of unknown origin needs this.
	var textLines: [SubSequence] {
		split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }
	}
}
