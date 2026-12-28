# Security Policy

## Reporting a vulnerability

Please do not open a public issue. Use GitHub's private vulnerability reporting
(Security tab › Report a vulnerability). Include the version, the steps to reproduce and the impact.
Reports are answered on a best-effort basis. This is a one-person project.

## Supported versions

Only the latest release is supported. Fixes are not backported.

## Security model

MinorIDE opens code from other people, runs developer tools on it and keeps passwords of saved
connections.

## Threats and protections

| Threat | Example | Protection |
|---|---|---|
| Stolen stored secrets | malware reads files in `~/Library` | passwords only in the Keychain (login keychain, no iCloud), settings files hold only item IDs, a project's items have Keychain accounts of their own |
| Malicious project | `.git/config` hooks, Composer scripts, PHPStan bootstrap files and extensions, formatter configurations and rules, a shell prompt that runs Git | **Restricted Mode**: until the user trusts the project, no Git, `gh`, gopls, TypeScript, Vue, golangci-lint, oxlint, Vitest, PHP, PHPStan, formatter, Composer or Run command is started for it and no shell starts by itself. Built-in parsers still work because they never execute code. Trust is stored per path outside the project. The compiled container of a Nette application is parsed as text too, it is never included |
| Hostile project files | a `.gitignore` or `.editorconfig` pattern that takes forever to match, a link to `/dev/zero` or a FIFO in place of a settings file | globs match without backtracking. Project settings files are read only as regular files within a size limit. The PHP parser has a nesting and time limit. Messages of a language server have a size limit |
| Terminal output | a remote host reads the clipboard or disguises a link | OSC 52 can neither read nor write the clipboard. Links open only on ⌘+click and only for `http`, `https` and `mailto`. Pasted text loses control characters, so it cannot end a bracketed paste. Programs inherit no open file, pipe or connection of the app |
| Credentials in a clone address | a token in the process table and `.git/config` | addresses with a password or token are refused; `http://` and `git://` are refused. Hooks and the `ext` transport are off |
| Docker escape to the host | a Compose file with privileged mode, host sharing, a mount of `~`, a `provider` program, a build reading folders outside the project or using the SSH agent | no Docker command in Restricted Mode. Before Up and Build the files are read again and such settings must be confirmed. Service names are passed after `--` (a warning, not a sandbox: builds and images run what the project says). Down and removal of containers never remove volumes, images are never removed by force, and both removals say first what goes away |
| PHP in a container | a project names another service or program in `.minoride/local.json` | read only in trusted projects, only a service the Compose file declares. No fallback to another PHP. Paths in reports are mapped back and only files inside the project are linked |
| Man in the middle | forged SSH host | Git runs SSH with `StrictHostKeyChecking=yes` (unless `GIT_SSH_COMMAND` is already set). An unknown key is added to `known_hosts` only after the user confirms its fingerprint, a changed one is never offered. A database tunnel asks before trusting an unknown host key and refuses a changed one |
| Forged update | compromised GitHub account | MinorUpdater: HTTPS only, SHA-256 of the archive, same Developer ID Team ID, no downgrade |
| Compromised dependency or CI | moved tag, malicious new version | `Package.resolved` pins commits, workflows and GitHub Actions are pinned by commit, release secrets are passed one by one |
| Local network attack | another process connects to the app | the app listens on a port only while PHP is debugged, and only on `127.0.0.1` (see [Debugging PHP](#debugging-php)). The sockets of an SSH tunnel and of Delve are in folders only the user can enter |
| Data loss | crash while saving, replace in files | atomic save preserving permissions, owner, extended attributes and symlink targets. Files that do not decode open read only. Replacing never writes characters the encoding cannot store. Local History. Crash backups. Deleted files go to the Trash |
| Path traversal | `../` in Composer manifests, links out of a project | autoload paths must stay inside the project, a project’s toolchain choice is taken only when it names an installed PHP or Go. Renaming and moving do not follow links out of it |

## Databases

SQLite files are opened through the system library with the schema untrusted. Connecting never
creates a file; **New…** in the connection form creates an empty one and replaces nothing. A
connection marked as production opens the file read only and denies attaching other files until the
user allows writing, which lasts while the project is open. A project's own connections are listed
only in a trusted project. SQL runs only on the user's command. The SQL history (the last 200
statements of a project) is kept in the app's own folder, readable only by the user. Statements of a
production connection and statements that may set a password (`IDENTIFIED`, `PASSWORD`) are not kept.

MySQL and MariaDB are reached with the app's own client. The server's certificate and name are
verified (against the system's authorities or a chosen CA file) and a server without TLS is refused.
**Exception:** for `localhost`, `127.0.0.1` and `::1` without a CA file nothing is verified and a
server without TLS is used in plain text. Another program on this Mac posing as the server can then
learn the password. `LOAD DATA LOCAL` and several statements in one query are never offered to the
server, and `mysql_clear_password` is refused. A read-only production connection asks for read-only
transactions before every statement and rolls back a transaction opened for writing. The server
still allows some administration (`SET GLOBAL`, `FLUSH`) and a stored procedure can lift the mode,
so only the privileges of the database user are a boundary.

PostgreSQL follows the same TLS rules. The password is only proven through `SCRAM-SHA-256`, and the
server has to prove that it knows it too. Cleartext and MD5 sign-in are refused. There is no channel
binding. Every statement is sent alone through the extended protocol, and `COPY` with the client is
refused. A read-only production connection runs each statement in a read-only transaction of its own,
which cannot be turned into a writing one. Functions reaching outside the database (`dblink`,
`COPY … TO PROGRAM` of a superuser) and server administration are not covered, so here too the
privileges of the database user are the boundary.

Redis has no way to ask for TLS on a plain connection. `localhost` without a CA file is therefore always used in plain
text, any other server only over verified TLS. The password is sent with `AUTH` as it is. A read-only production
connection sends only commands on a list of those that change nothing, anything else is refused before it leaves the app.
Commands that may hold a password are not kept in the history. The rules of the server's user (ACL) are the boundary.

A database in a Docker container is reached through a Unix socket in a private temporary folder, each connection is one
`docker exec` of a fixed script. The container, host and port are checked and passed as arguments, the password goes only
through the connection. Who can use Docker on this Mac controls the containers anyway.

An SSH tunnel is the system `ssh` forwarding a Unix socket in a private temporary folder, with
agent and X11 forwarding off; `~/.ssh/config` applies, including its proxy commands and forwards (a
forward whose port is taken is skipped).
The database connection, with its TLS rules, goes through the socket: `localhost` then means the SSH
server, and without a CA file the unverified or plain connection runs inside SSH up to that server.
Questions of `ssh` are shown to the user. Answers travel through named pipes, never through
arguments, the environment or a file. A password or passphrase is remembered only on request, in
the Keychain, and is filed under the exact question, a password also under the users, hosts and
ports of the route as `ssh -G` reads them (the ports of a jump host's own jumps are not followed),
so another server or key never receives it. Text
a server asks on its own is never taken for a host key question. `ssh` runs under a fixed script
that ends it when the app quits or crashes.

## Files on servers

A file edited on a server has a copy in `~/Library/Application Support/MinorIDE/Remote`, in a folder only the user can
enter. The copy is removed when its editor closes with nothing left to upload. Its saved versions, and versions of the
server replaced over a comparison, stay in Local History like those of other files. An upload goes through a private
temporary file of the server and replaces the file only while its checksum is the one last read. The checksum tells
accidental changes, not forged ones, and a moment between the check and the write remains.

An upload of several files replaces a file without a comparison only when the server has a version of it from the last
50 commits that changed it, and creates one only when the server has none. Files not in Git are not chosen by default,
symbolic links are never uploaded this way and nothing is deleted on the server.

## Temporary files and caches

Temporary files carry the number of the process that made them. They are removed after use. What a crash or a quit left
behind is removed at the next launch and then daily (in `.minoride/` of a trusted project when it opens). Cached PHP
declarations go after 30 days without use, the oldest Local History versions and changes of several files when
they take more than 1 GB together (or the limit in Settings).

## Environment of started programs

Git, `gh`, gopls, Node.js with the servers of TypeScript and Vue, `npm`, `go`, `dlv`, PHPStan, golangci-lint, oxlint, Vitest, the PHP formatters, Docker and the `ssh` of a tunnel get the app's environment with `PATH`, `GOPATH`, `GOPRIVATE`,
`GOFLAGS`, `SSH_AUTH_SOCK`, `DOCKER_HOST` and `DOCKER_CONTEXT` taken from the login shell. The terminal starts a login shell with the
app's environment. Variables set for the app are therefore visible to all of them. The PHP that
generates stubs gets only `PATH`, `HOME` and `TMPDIR`. With PHP in a container it is started through
`docker compose exec`, which gets the environment of Docker.

The debugger starts `dlv` only in a trusted project. It builds and runs code of the project.
Delve listens on a Unix socket in a folder only the user can open, which also holds the built
program and is removed with the session. It gets the same environment as Go. The debugged
program inherits it and gets no input. Breakpoint conditions and watched expressions are evaluated
by Delve in the stopped program. Calls of its functions are refused. Program arguments, conditions
and watches are stored in the app's preferences, so they are no place for passwords. A line of
arguments the user chooses not to remember is neither stored nor shown. Apart from that, secrets
are recognized by name only: arguments named like one (or holding an address with a password) are
not stored and are masked in the Debug panel, and a condition or watch comparing such a name with a
literal is not stored.

### Debugging PHP

Debug File, Listen for Xdebug Connections and the connection check of the Xdebug section listen on a TCP port of
`127.0.0.1`, only in a trusted project and only until they end. Debug File takes a free port, the other two the port set
in settings.json (9003 by default). One connection is taken at a time and one that does not speak the protocol of
Xdebug is refused. The protocol knows no password, so another program on this Mac can pose as the debugged script: it
then learns the breakpoints with the paths of their files and can show made-up values, output and positions. An
expression the user evaluates, watches or gives a variable as its new value runs as PHP in the stopped script, calls included.

### Debugging in a browser

Debug in Browser starts a browser installed on this Mac, only in a trusted project, with the address the user confirms. It is
controlled through pipes, so no port opens that other programs could use. Its profile is in the app's data folder, readable
only by the user and separate for each project: it has none of the user's cookies, passwords or extensions, but keeps the
logins made in it until the folder is deleted. The page runs as in any browser. Watched expressions that might change it are
refused until the user runs one by hand, a new value of a variable and the condition of a breakpoint run in it as JavaScript. Source maps are read from the script
or from a file beside it in the project and nothing is downloaded for them. An address with a password is not stored.

### Debugging in Node

Debug File and Debug Tests run a script or Vitest of a trusted project with Node on this Mac, or in the running Compose service
where its packages were installed. Node opens no port for the debugger: two scripts that are a part of the app pass its messages
through pipes and a Unix socket in a temporary folder that only the user can enter, removed when the program ends. They are loaded
by `NODE_OPTIONS`, so into every process of Node that the program starts. Values of secret variables of a run configuration go through the
environment, never the arguments. When the app quits, the program ends too.

## Run, tests and Git

Run configurations are read from `.minoride/local.json`, and shared ones from `.minoride/run.json`, in a trusted
project only and start only when the user picks one. A shared one comes from the repository like the code it starts:
whoever can change that file or the code gets the values of its secret variables when the user runs it. The file itself holds only their names. They run files inside the project, tests or Composer scripts. Arguments that seem
to hold a password or token are refused. A variable that seems secret by its name, or as an address
with a password, goes to the Keychain unless the user decides otherwise, and the file keeps only its
name. The value is then given to the started program in its environment, where its child processes
and other programs of the user can read it. A container gets it through the environment of `docker`,
only the name is in the arguments.

Run commands are fixed argument lists without a composed shell string. Composer scripts and tests
run code of the project, so they need a trusted project. A test run writes its report to the user's
temporary folder, deleted once read. Only files inside the project are linked from it. A commit,
branch switch, pull or push from the Git panel runs the project's Git hooks and the transports its
Git configuration allows. Passwords come only from the SSH agent or a Git credential helper.

## Preview, pull requests and schemas

The Markdown preview leaves out HTML, runs no scripts, and its policy forbids every request. Pictures come only from the folder of
the document. Links open in the browser, only `http`, `https` and `mailto`. Pull requests are read by the user's `gh`, which keeps
its own sign-in, the app never sees the token. A JSON Schema is read only from the project, one on the web is not fetched. Copied
texts are kept in memory until the app quits, those another app marks as concealed are not offered.

## Planned

Not built yet, and needs its protection and test when it is: run configurations (off in Restricted Mode).

## Code rules

- No secret in the repository, logs, crash data, settings files or SQL history.
- Every action that starts a process for a project checks trust itself, not only the menu that offers it.
  Windows that run Git close when the project returns to Restricted Mode.
- Processes start with an argument array (`ToolProcess`), never through a shell with a composed
  string. Shells run only to read the login environment, to relaunch after an update (without user
  data) and, with fixed scripts, to copy the output of `go test` into its report, to pass the
  questions of `ssh` and their answers through pipes, to end `ssh` with the app and to hand Git the plan
  of an interactive rebase. A terminal on a server starts the login shell of the user there, the folder
  is quoted.
- Hardened runtime without exceptions (`disable-library-validation`, `allow-jit` and similar are forbidden).
- A web page asked for by gopls opens in the browser only from this Mac itself or from `https://pkg.go.dev`.
- The servers of TypeScript and Vue are installed only when the user agrees: `npm ci` with fixed versions and SHA-512 checksums of all packages (`Resources/LanguageServers`), without scripts of the
  packages, in a folder of the app where no `.npmrc` of a project applies. It runs the TypeScript found in the project, so only in a
  trusted one, and may not download type declarations by itself.
- Network access only for update checks (can be turned off) and what the user asks for. Git ›
  Remotes… asks the server of a new address with `git ls-remote` before it saves it, and loads
  `https://<host>/favicon.ico` of each remote: without cookies, size limited, bitmap formats only,
  nothing kept on disk. The unknown key of an SSH server is added to `known_hosts` only after the user
  confirms its fingerprint.
- Parsers of untrusted input never trap and have size or time limits.
