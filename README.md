# MinorIDE

A native IDE for PHP and Go on macOS, written in Swift. Status: in development, no public release yet.

## Features (current)

- Own editor (rope, Core Text rendering, folding, find and replace, local history)
- Go: gopls integration (completion, navigation, hover, diagnostics, rename, formatting)
- PHP, Latte and NEON highlighting; PHP and NEON syntax errors, unpaired Latte tags, navigation between Latte templates and presenters, unused PHP imports and unknown classes and functions from the own parser and index; completion, jump to definition and hover from an own index, which also covers class names in NEON for definitions, usages and rename and typed expressions in Latte templates, whose usages and renames are covered too, more intelligence is planned in-app (no LSP)
- Run menu in trusted projects: the open PHP file or Go package, `go test`, PHPUnit and Nette Tester (all or the open file), Composer install, update and scripts, in terminal tabs; failed tests listed in the bottom panel with a jump to the line
- PHPStan in trusted projects with a PHPStan configuration: saved files and, on request, the whole project
- PHP formatting in trusted projects by DressCode or PHP CS Fixer (the project’s `vendor/bin`, else the one on PATH): ⌥⌘L formats the whole file by the project’s configuration, without one by PSR-12; format on save (Settings) only with a configuration and only for the files it covers; PHP CS Fixer works on a temporary copy (with PHP in a container in `.minoride/`)
- Git in trusted projects: changed files with a comparison against the last commit, whole files in or out of the commit, commit and amend, discard (the current version moves to the Trash), branches (switch, create), fetch, fast-forward pull and push
- Docker in trusted projects: the services of the project’s Compose file with their state; up (with a warning for privileged mode, host sharing or paths outside the project), stop, restart, down (volumes stay), build, logs and a shell in terminal tabs; all containers (start, stop, restart, remove, logs, shell, processor and memory use) and images (remove), removal only after showing what goes away
- PHP in a container: File › Toolchains… can choose a service of the Compose file as the project’s PHP; PHP files, PHPUnit, Nette Tester, Composer, PHPStan and the built-in declarations then run through `docker compose exec`, with paths mapped from the service’s mounts (the service has to run and mount the project folder)
- Quick Open, Find in Files with scopes and replace preview, Git change gutter, terminal
- SQLite, MySQL (5.7+), MariaDB (10.2+) and PostgreSQL (10+) databases (own clients; `mysql_native_password`, `caching_sha2_password` and `SCRAM-SHA-256`; optional CA file): tables and columns in the right panel, SQL from an editor tab (the selection or the statement at the cursor, ⌃⌘↩) with results in the bottom panel (up to a chosen number of rows, 1 000 by default; can be stopped); a new empty database can be created from the connection form; the chosen connection is remembered per project; production connections are read only until writing is allowed
- Saved database (also through an SSH tunnel) and server connections, English and Czech UI
- Update checks from GitHub Releases (Settings › Updates)

## Requirements

macOS 26 or newer on Apple Silicon (arm64 only), Xcode 26 with the Metal Toolchain component
(`xcodebuild -downloadComponent MetalToolchain`, needed by SwiftTerm).

## Build and test

```bash
xcodebuild test -scheme MinorIDE -destination 'platform=macOS,arch=arm64'
swiftlint lint --strict
Tools/l10n.sh generate    # after editing Resources/Localization/en-US.json
```

SwiftTerm has a build plugin. Xcode asks once to trust it; on the command line before that, add
`-skipPackagePluginValidation`. CI trusts only the commit named in `.github/trusted-package-plugins.json`,
so review the plugin and update that file with every new SwiftTerm version.

## Architecture

The project is an Xcode project with synchronized folders; all build settings are in `Config/*.xcconfig`
(identity in `App.xcconfig`, version in `Version.xcconfig`). It is built on
[minor-swift-core](https://github.com/novami/minor-swift-core) (MinorKeychain, MinorUpdater)
and the [minor-swift-starter](https://github.com/novami/minor-swift-starter) template.

- `App/` — entry point, menus, windows. The workspace window is AppKit, settings and panels are SwiftUI .
- `Core/` — engine code below the UI: `Text` (rope), `Highlight`, `Editor`, `LSP` (gopls client),
  `Project`, `Database`, `Remote`, `Security`, `Localization`, `Support`. Everything except `Editor`
  must not import AppKit. Default actor isolation is MainActor, so these folders are marked `nonisolated`.
- `Features/` — UI features (editor, project, settings, database).
- `Tests/` — XCTest. `Resources/` — language files, help book, licenses. `Tools/` — localization generator, icon script.

Design decisions:

- Swift only; no new Go code. The editor is own (rope, Core Text), no `NSTextView`: multiple cursors, folding and large files need that control.
- Database clients (MySQL, PostgreSQL) are own, over Network.framework; SQLite through the system library.
  TLS always verifies the certificate; the exception is a server given as `localhost`, `127.0.0.1` or `::1`
  without a CA file, which is used with unverified TLS or, offering none, without it. A connection marked as production opens read only; writing is
  unlocked by hand for the session. This guards against mistakes, the permissions of the database user are the boundary.
- SSH tunnels use the system `ssh -L` to a Unix socket in a private folder, so TLS to the database
  still works and the app itself listens on nothing.
  A fixed shell script ends `ssh` once the app is gone, also after a crash.
  An unknown host key is confirmed in a dialog; a changed one is refused. Passwords and passphrases
  reach `ssh` through an askpass script and named pipes, and can be remembered in the Keychain.
- PHP: own lexer, parser, index and type inference in `Core/PHP` (no LSP). Built-in functions and
  classes (stubs) are generated through Reflection by the selected PHP and cached per version.
  Formatting is done by external tools (DressCode, PHP CS Fixer), the app has no PHP formatter of its own.
- Go: own LSP client and `gopls`.
- Go debugging: own DAP client and Delve (`dlv dap`) over a Unix socket in a private folder, so no
  network port opens. Interactive PHP debugging (Xdebug) comes later.
- PHP and Go toolchains: existing installations are detected (Homebrew, `/usr/local`, asdf, mise, `~/sdk`, PATH) and a trusted project can choose among them; MinorIDE
  downloads no PHP, a missing one is installed with Homebrew. Project settings live in `.minoride/` inside the project, trust decisions outside it.
- Project search stays the Swift implementation without an index .
- Distribution: Developer ID, notarization and MinorUpdater only. No sandbox, hardened runtime.

## Roadmap

Done: editor, Go through gopls, localization, project search, migration to the Minor base, PHP tokenizer and parser, PHP syntax errors and index diagnostics, PHPStan, PHP formatting, run and tests, test results, Go debugger (breakpoints with conditions, stepping, variables, expressions, goroutines), Git changes, commit, branches and remotes, Docker with PHP in a container, SQLite, MySQL, MariaDB and PostgreSQL databases, SSH tunnels.
Also done: Nette, Latte and NEON. Next: a signed first release.
After the first release: Xdebug, Redis, Node.js tooling, more languages.

## Dependencies

- minor-swift-core (`upToNextMinorVersion` from 0.1.1), MIT.
- [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) 1.99.4 (pinned exactly; its build plugin runs `git` and a code generator at build time), MIT. The licence text is in
  `Resources/Licenses/SwiftTerm.txt` and in the About window.

Everything else uses Apple system frameworks. PHP and Go tools (PHPStan, DressCode, PHP CS Fixer, Composer, gopls, …) are only run as external programs. A new dependency needs a discussion first.

## Releases

A tag `X.Y.Z` runs `release.yml`: lint, tests, build, Developer ID signing, notarization and a GitHub Release with
`MinorIDE-X.Y.Z.zip`. **A release fails until these repository secrets exist:** `DEVELOPER_ID_P12`,
`DEVELOPER_ID_P12_PASSWORD`, `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8`. Set `DEVELOPMENT_TEAM` in
`Config/App.xcconfig` first.

## License

MIT, see [LICENSE](LICENSE). Contributing: [CONTRIBUTING.md](CONTRIBUTING.md). Security: [SECURITY.md](SECURITY.md).
