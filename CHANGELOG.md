# Changelog

All notable changes are listed here. The project has no tagged release yet.

## Unreleased

- Migration to the Minor common base: Xcode project with `Config/*.xcconfig`, MinorLog, MinorKeychain, MinorUpdater, SwiftTerm 1.18.0, XCTest, SwiftLint `--strict` in CI.
- Full-text PHP tokenizer (`Core/PHP`) for the upcoming parser; the highlighter knows `die`, `__halt_compiler` and magic constants.
- PHP parser, first part: declarations and statements with error recovery into a flat syntax tree; expressions are not parsed yet.
