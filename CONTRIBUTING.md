# Contributing

MinorIDE is a native macOS IDE for PHP and Go, written in Swift for Apple Silicon (macOS 26+). Build and layout: [README.md](README.md).

## Workflow

- `xcodebuild test -scheme MinorIDE -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled YES -parallel-testing-worker-count 4` runs the XCTest suite in half the time of a run without the last two options, so test classes must not share files, ports or saved settings; `swiftlint lint --strict` must be clean. Run both before every push: CI lints pull requests and runs the tests and a Release build on those that change Swift code, project settings or package versions, because its compiler is older than the current one. On `main` they run only for a release commit or when started by hand. A release needs passed tests of its commit.
- Small commits, each with a test for the main path. Every PHP capability starts with a marker test. Every fixed parser bug gets a fixture.
- Releases: a tag `X.Y.Z` runs `release.yml` (see [README.md](README.md#releases)).

## Rules

- Swift only, tabs, Swift 6 strict concurrency. Default isolation is MainActor, so new files in `Core/` (except `Editor`) declare `nonisolated`.
- Modules below the UI (everything in `Core/` except `Editor`) must not import AppKit. The main thread is for UI only.
- No new dependency without discussion. No reference to competing IDEs in UI, code or docs.
- PHP intelligence is built into the app (no LSP), LSP is only for gopls, TypeScript and Vue. The PHP parser must never trap (no `!`, checked indexes, time limit).
- Processes start with an argument array, never through a shell with a composed string. Tools that run to their end go through `ToolProcess`. See [SECURITY.md](SECURITY.md).
- File patterns are matched with `Glob`, folders of a project are read with `DirectoryReader`, settings files of a project (possibly hostile) with `BoundedRead`.
- Code, comments and documentation in simple US English. Czech only in translations.

## Localization

Every UI text is `Strings.<key>`. Add the English text to `Resources/Localization/en-US.json` and the Czech, German, Spanish, French, Japanese and Polish to `cs-CZ.json`, `de-DE.json`, `es-419.json`, `fr-FR.json`, `ja-JP.json` and `pl-PL.json`, run `Tools/l10n.sh generate`, and commit the JSON files with `Strings.swift` in one commit. Czech, German, Spanish, French, Japanese and Polish must stay complete and unused keys fail the check (`ToolingTests`). Texts that stay English in every language are listed in `$meta.keepEnglish` of `en-US.json` and are not translated: names of tools, technologies and protocols, Git operations and states, code terms and parser messages. Menus, running and debugging, navigation, descriptions, settings, dialogs, confirmations and Help are translated. A translation of a kept text fails the check. One key serves one meaning: reuse a key only where the same word means the same thing (Cancel in every dialog), and add a separate key where it is a different part of speech or role (a field placeholder is not a command). Leave room for text up to 40 % longer than English in buttons, tabs and labels.

The Help book is generated from one source, never edit `Resources/MinorIDE.help/**/*.lproj` by hand. The page structure is in `Tools/Help/Pages/<page>.html` with `{{key}}` placeholders and the texts of each language are in `Tools/Help/Texts/<locale>.json` (inline `<b>`, `<i>`, `<code>` and `<a href>` must match the English text, kept English labels stay English). Run `Tools/l10n.sh generate` and commit the sources with the generated files, `ToolingTests` fails when they differ. Adding a language means adding one file. Write texts in sentence case without a trailing colon or ellipsis and add them in code with `.label`, `.titleCased` (menus and buttons, English only) and `.withEllipsis`, so one string serves every form. A language sets `labelSuffix` in `$meta` when its colon differs (French: no-break space and colon).

## UI

Follow the [Apple HIG](https://developer.apple.com/design/human-interface-guidelines/): the standard menu bar and shortcuts (never override system ones), sheets instead of modal dialogs, a Settings window (⌘,) that applies changes immediately, system colors and dark mode, VoiceOver and full keyboard control. Background work never blocks the UI. Errors say what happened and what to do. Destructive actions have a preview and confirmation.

Lists and tables take their sizes and fonts from `MinorMetrics` (package `MinorUI`): `list` for rows of one line, `twoLineList` for rows with a second line, `dataGrid` for results. Only lists that follow the editor font (blame, completion) set their own.

## Performance

Changes to the editing path must stay within budget (M2 reference hardware): key press to commit p99 < 8 ms, relex of a line < 1 ms, open a 10 MB file < 300 ms, PHP parse of a common file < 2 ms, open by name < 50 ms, idle memory < 100 MB (each of five launches). `BudgetBenchmarkTests` checks them in a Release build (the command is in the file). Language intelligence, databases and Docker start lazily. Lists are virtualized, UI updates from background work are coalesced.
