# MinorIDE

A native IDE for PHP and Go on macOS, written in Swift. In active development, see the [changelog](CHANGELOG.md).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/editor-dark.png">
  <img src=".github/images/editor-light.png" alt="Two PHP files side by side, the project tree colored by Git and the call hierarchy of a method">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/git-dark.png">
  <img src=".github/images/git-light.png" alt="Changed files chosen for a commit, compared with the last commit">
</picture>

## Features (current)

- Own editor (rope, Core Text rendering, folding, matching brackets and quotes, find and replace, bookmarks, split view, local history)
- Own code templates, offered by completion in the files of their language, statements around the selection and after a dot in PHP, doc comments of PHP functions
- Selection by the structure of the code, other places of the name at the cursor, names of parameters and types shown in the code (PHP and Go)
- Markdown preview, history of the clipboard, scratch files outside of projects
- YAML and JSON checked as they are written, Compose files, GitHub workflows and actions and `composer.json` also by schema, other files by the JSON Schema they name in the project
- Go: gopls integration (completion, navigation, type and call hierarchy, hover, diagnostics, rename, formatting)
- TypeScript, JavaScript and Vue 3 components: completion with imports, navigation, call hierarchy, hover, diagnostics, quick fixes, rename and formatting by the servers of TypeScript and Vue, installed by the app on request
- PHP, Latte and NEON highlighting and syntax errors (own lexer and parser, no LSP)
- PHP intelligence from an own index and type inference: completion, jump to definition, hover, parameters of calls, find usages, type and call hierarchy, rename, extract variable, constant, property, parameter and method, inline variable and method, change signature, move class, safe delete, unused imports, unread variables and private members, unknown classes, functions, methods and properties, variables without a value, unknown constants, deprecated code, values of a wrong type, wrong numbers of arguments
- Types in PHP follow the templates of doc comments (`@template`, `Selection<User>`, `class-string<T>`), keys of arrays, callbacks and checks of the class
- SQL in strings of PHP: colored, completed and checked by the open connection, run from the code with values asked for. Tables, columns and related rows of `Nette\Database` are completed and described too. Without an open connection the tables come from the SQL migrations of the project, which are only read, and Compare with Database shows how a database differs from them
- Services of a Nette application from its configuration and compiled container: a list, jump from names, missing and ambiguous ones reported at constructors
- NEON: class names with jump, usages and rename. Latte: tag pairing, warnings for links to unknown presenters, actions and signals, navigation between templates and presenters, typed completion of the variables a presenter gives, forms and their fields, blocks, included files and own filters, hover, usages and rename, also of variables and form fields shared with PHP, presenters, actions, signals and components with their templates and links, undone as a whole
- HTML and CSS: completion of elements, attributes, properties and values, variables of all styles of the project
- CSS classes in Latte, Vue, HTML, PHP and scripts: completion from the styles of the project and of the npm packages it imports, jump to the rule and back, usages, rename with a preview, scoped styles of Vue only in their component
- Run menu in trusted projects: the open PHP file, Go package or Node script, `go test`, PHPUnit, Nette Tester and Vitest (all or the open file), Composer install, update and scripts, in terminal tabs. Configurations with arguments and environment variables, shared with colleagues in `.minoride/run.json` on request. Failed tests listed in the bottom panel with a jump to the line, tests with coverage mark the lines they ran (PHP, Go and Vitest). Single tests run from the gutter, failed ones again. Profiles of a PHP file (Xdebug) or of the tests of a Go package
- PHPStan, golangci-lint and oxlint in trusted projects with their configuration: saved files and, on request, the whole project
- Composer packages checked on request: known vulnerabilities, newer versions and abandoned packages at their lines of `composer.json`
- PHP formatting in trusted projects by DressCode or PHP CS Fixer (the project’s `vendor/bin`, else the one on PATH): ⌥⌘L formats the whole file by the project’s configuration, without one by PSR-12. Without either tool the app applies PSR-12 itself, and Format › Set Up PHP Formatter… installs one with Composer. Format on save (Settings) only with a configuration and only for the files it covers, PHP CS Fixer works on a temporary copy (with PHP in a container in `.minoride/`)
- Git in trusted projects: changed files with an editable comparison against the last commit, whole files, single changed places or single lines in or out of the commit, untracked files in a group of their own (added also from the project tree), commit and amend, discard (the current version moves to the Trash), branches (switch, create, pull, merge, rebase, rename, delete), fetch, pull (fast-forward, or a merge or rebase on request), push, push to a chosen remote branch, remotes (add, remove), clone, stashes, cherry-pick, interactive rebase, history and blame, worktrees, pull requests and runs of GitHub Actions with errors that lead to the files (with the `gh` tool)
- Docker in trusted projects: the services of the project’s Compose file with their state. Up (with a warning for privileged mode, host sharing, a provider program or paths outside the project, also in a build, asked before Up and Build), stop, restart, down (volumes stay), build, logs and a shell in terminal tabs. All containers (start, stop, restart, remove, logs, shell, processor and memory use) and images (remove), removal only after showing what goes away
- PHP in a container: File › Toolchains… can choose a service of the Compose file as the project’s PHP, PHP files, PHPUnit, Nette Tester, Composer, PHPStan and the built-in declarations then run through `docker compose exec`, with paths mapped from the service’s mounts (the service has to run and mount the project folder)
- Go debugger (Delve) in trusted projects: breakpoints with conditions or messages to log, stepping, variables, watches, goroutines, debugging a test at the cursor
- JavaScript, TypeScript and Vue debugger in trusted projects: a page in Chrome, Edge, Brave or another browser based on Chromium, with a profile of its own for each project, breakpoints with conditions or messages to log, stepping, variables, watches and the console, and the same in Node for scripts and Vitest tests (a file or the one at the cursor), also in a container. Exceptions that go through the project's code stop on request
- Toolbar with Back and Forward, the Git branch, run, tests, pull, push and commit (customizable), a clickable path to the file, class and function at the cursor, and the language of a file changeable per file or extension
- Quick Open, Find in Files with scopes and replace preview (without what Git ignores, `node_modules` and Composer packages, folders can be excluded and included in the project tree), moving and renaming of files and folders with the paths that lead to them, Git change gutter, terminal
- SQLite, MySQL (5.7+), MariaDB (10.2+) and PostgreSQL (10+) databases (own clients; `mysql_native_password`, `caching_sha2_password` and `SCRAM-SHA-256`. Optional CA file): tables and columns in the right panel, a diagram of tables and their foreign keys, SQL from an editor tab (the selection or the statement at the cursor, ⌘↩) with results in the bottom panel (up to a chosen number of rows, 1 000 by default. Can be stopped), the plan of a statement with large tables that it reads whole, a new empty database can be created from the connection form. The chosen connection is remembered per project. Production connections are read only until writing is allowed
- Databases inside Docker containers without a published port, over `docker exec`
- Redis and Valkey: keys in folders by their names, their content, expiration and memory, commands from an SQL editor tab, only reading ones without allowed writes
- Saved database (also through an SSH tunnel) and server connections, files edited on a server over SSH with a check for changes made there meanwhile, upload of all changed files or those of a commit, English, Czech, German, Spanish, French, Japanese and Polish UI
- Update checks from GitHub Releases (Settings › Updates)

## Download

Get the latest `MinorIDE-X.Y.Z.zip` from the [Releases](https://github.com/novami/minor-ide/releases/latest) page, unpack it and drag `MinorIDE.app` to Applications. The app updates itself from the same releases.

## Requirements

macOS 26 or newer on Apple Silicon (arm64 only), Xcode 26.

## Build and test

```bash
xcodebuild test -scheme MinorIDE -destination 'platform=macOS,arch=arm64'
swiftlint lint --strict
Tools/l10n.sh generate    # after editing Resources/Localization/en-US.json
```

## Architecture

The project is an Xcode project with synchronized folders. All build settings are in `Config/*.xcconfig`
(identity in `App.xcconfig`, version in `Version.xcconfig`). It is built on
[minor-swift-core](https://github.com/novami/minor-swift-core) (MinorKeychain, MinorUpdater, MinorUI)
and the [minor-swift-starter](https://github.com/novami/minor-swift-starter) template.

- `App/` — entry point, menus, windows. The workspace window is AppKit, settings and panels are SwiftUI.
- `Core/` — engine code below the UI: `Text` (rope), `Highlight`, `Editor`, `LSP` (client of gopls and TypeScript), `PHP`,
  `Nette` (NEON, Latte), `Project`, `Database`, `Debug`, `Docker`, `Remote`, `Security`, `Localization`, `Support`. Everything except `Editor`
  must not import AppKit. Default actor isolation is MainActor, so these folders are marked `nonisolated`.
- `Features/` — UI features (editor, project, settings, database, terminal).
- `Tests/` — XCTest. `Resources/` — language files, help book, licenses. `Tools/` — localization and Help book generator, icon script.

Design decisions:

- Swift only. No new Go code. The editor is own (rope, Core Text), no `NSTextView`: multiple cursors, folding and large files need that control.
- Database clients (MySQL, PostgreSQL, Redis) are own, over Network.framework. SQLite through the system library.
  TLS always verifies the certificate. The exception is a server given as `localhost`, `127.0.0.1` or `::1`
  without a CA file, which is used with unverified TLS or, offering none, without it. A connection marked as production opens read only. Writing is
  unlocked by hand for the session. This guards against mistakes, the permissions of the database user are the boundary.
- SSH tunnels use the system `ssh -L` to a Unix socket in a private folder, so TLS to the database
  still works and the app itself listens on nothing.
  A fixed shell script ends `ssh` once the app is gone, also after a crash.
  An unknown host key is confirmed in a dialog, a changed one is refused. Passwords and passphrases
  reach `ssh` through an askpass script and named pipes, and can be remembered in the Keychain.
- PHP: own lexer, parser, index and type inference in `Core/PHP` (no LSP). Built-in functions and
  classes (stubs) are generated through Reflection by the selected PHP and cached per version.
  Formatting is done by external tools (DressCode, PHP CS Fixer). A project without them gets basic PSR-12 from the app (`PHPLayout`), which changes only whitespace and the case of keywords, compares the tokens afterwards and never adds or removes code.
- Go: own LSP client and `gopls`.
- TypeScript and JavaScript: the same client and `typescript-language-server` with the project's TypeScript up to version 6. Vue components have
  `@vue/language-server` beside it, which asks TypeScript through the app (`CompanionServer`). They take hundreds of MB, so they run only while such a file is open.
- Go debugging: own DAP client and Delve (`dlv dap`) over a Unix socket in a private folder, so no
  network port opens.
- PHP debugging: own DBGp client for Xdebug 3 (no library). Debug File starts `php` with Xdebug
  pointed at a free loopback port (also in the Compose service chosen as the project's PHP, with
  paths mapped from its mounts). Listen for Xdebug Connections waits for scripts started elsewhere on
  `127.0.0.1:9003` (`xdebug_port` in settings.json), one connection at a time. Exceptions stop the script
  through breakpoints on `Exception` and `Error`, a wildcard would stop at warnings too. A running script cannot be paused,
  Xdebug has no command for it on macOS. Nothing listens in
  Restricted Mode, and the Xdebug section of the bottom panel checks PHP, the extension, the port and
  the connection from PHP.
- Browser debugging: own client of the Chrome DevTools Protocol over pipes, so no network port opens, and own reader of
  source maps (no library, no Node). A script waits before it runs until its breakpoints are set. The file of the project is
  found by the end of the address, as nothing says which folder a server shows. Safari has no protocol for it.
- Node debugging: the same client, but instead of `--inspect`, which opens a port, a script of ours loaded into every process of
  the program connects to the debugger of V8 from a thread beside it. Another one starts the program and passes the messages by
  its input and output, so it works in a container the same way (`Resources/NodeDebug`). V8 does not stop before CommonJS modules run,
  so they are announced when they load. Vitest runs in processes (`--pool=forks`), as threads cannot be reached like this
- PHP and Go toolchains: existing installations are detected (Homebrew, `/usr/local`, asdf, mise, `~/sdk`, PATH) and a trusted project can choose among them, MinorIDE
  downloads no PHP, a missing one is only suggested (`brew install php`). Project settings live in `.minoride/` inside the project, trust decisions outside it.
- Project search stays the Swift implementation without an index.
- Distribution: Developer ID, notarization and MinorUpdater only. No sandbox, hardened runtime.

## Roadmap

Done: editor, Go with gopls and Delve, TypeScript, JavaScript and Vue, PHP (parser, index, diagnostics, PHPStan, formatting), Nette, Latte and NEON, run and tests, Git, Docker with PHP in a container, SQLite, MySQL, MariaDB, PostgreSQL and Redis with SSH tunnels. Later: more languages.

## Dependencies

- minor-swift-core (`upToNextMinorVersion` from 0.2.0), MIT.

Everything else uses Apple system frameworks. PHP and Go tools (PHPStan, DressCode, PHP CS Fixer, Composer, gopls, the TypeScript server, …) are only run as external programs. A new dependency needs a discussion first.

## Releases

A tag `X.Y.Z` runs `release.yml`: a check that the tests of the commit passed on `main`, build, Developer ID signing, notarization and a GitHub Release with
`MinorIDE-X.Y.Z.zip`. It needs these repository secrets (a fork has to set its own): `DEVELOPER_ID_P12`,
`DEVELOPER_ID_P12_PASSWORD`, `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8`, and its own `DEVELOPMENT_TEAM` in
`Config/App.xcconfig`.

## License

MIT, see [LICENSE](LICENSE). `Resources/PHPManual` holds descriptions from the PHP Manual, © the PHP Documentation Group, under [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/). `Resources/WebData` holds names of HTML and CSS from Microsoft's [vscode-css-languageservice](https://github.com/microsoft/vscode-css-languageservice) and [vscode-html-languageservice](https://github.com/microsoft/vscode-html-languageservice), under MIT. Contributing: [CONTRIBUTING.md](CONTRIBUTING.md). Security: [SECURITY.md](SECURITY.md).
