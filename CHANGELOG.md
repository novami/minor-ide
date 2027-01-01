# Changelog

All notable changes are listed here.

## Unreleased

## 0.27.0 - 2027-01-01

- New colors of code. The default ones are muted: names of types, variables and properties keep the color of the text and the light green is gone. Settings › Editor › Code colors shows a sample of each and switches every open editor to Vivid or Blue and Sand, each for the light and the dark appearance.
- The font, the size and saving by itself moved from Settings › General to a tab of their own, Editor.
- Tabs of the settings window are in one frame, the selected one has the accent color.
- Fixed: In PHP the name of a constant or of an enum case had another color where it was declared than where it was used, unless it was in capitals.
- Fixed: In Latte an expression printed without a variable, such as `{State::Paid->value}` or `{count($items)}`, was colored as the name of a tag.
- The bottom panel wastes less room. In Debug the controls stand next to the switch to Xdebug and the frames and the output of the program have titles, Xdebug has its settings beside the checks, Search puts both fields next to each other in a wide window, and SQL keeps no empty row for its status. The Git section says what its empty half is for.
- Fixed: The Xdebug section hid the result of Verify Connection and most of its checks in a low panel. The panel now grows for them and shows the result.
- Fixed: Messages of the debugger and of breakpoints that only log were glued to the output of a program that did not end its last line, as most PHP scripts do not. They now start on a line of their own.
- When Xdebug is missing, its check says what to do when the installed PHP is too new for Xdebug.
- Fixed: When a presenter or component had changes that were not saved, links, forms and components in Latte templates led to a wrong place in it and could not be renamed. So a second rename right after a first one could be refused.
- Fixed: The Settings window did not grow for the warning about a settings.json that is not valid, which cut its first and last rows.
- Settings › Formatting has format on save in a group of its own, which says when it applies: PHP only in projects with a configuration of DressCode or PHP CS Fixer, other languages with a language server that formats them.
- Settings › Tools says at each tool what is not available without it.
- Fixed: Why an update could not be installed, and that the debugger of Go closed the connection, was said in English in every language.

## 0.26.0 - 2026-12-31

- Database › Migrations › Compare with Database shows in a window how a database differs from the SQL migrations of the project: tables, columns with their types and default values, foreign keys and indexes that are missing, different or only in the database, with both definitions next to each other and a link to the migration. Other names of the same type, as `int(11)` and `integer`, or writings of the same default value, as `0` and `'0'`, are no difference, nor are other names of an index, and tables that the migrations change in a way MinorIDE does not understand are listed apart. When only the foreign keys or indexes of a table cannot be told, the window says so. The database is only read.
- Fixed: A text taken back with Undo to what is saved no longer counts as unsaved, so closing its tab does not ask.
- Fixed: The Git section had no room for the list of changed files in a low panel, and the SQL section none for the result. The panel now grows for them, and after the first start it is higher.
- Fixed: Undo Choice in the menu of a conflict is off until a side is chosen.
- Fixed: When debugging JavaScript, TypeScript and Vue, the variables kept showing the old value after Change Value and Evaluate Anyway, though the program already had the new one.
- What Node gives to every file (`exports`, `require`, `module`, `__filename`, `__dirname`) is listed after the variables of the file itself when debugging.

## 0.25.0 - 2026-12-30

- Fetch, Pull, Push, switching branches, merge, rebase and other longer Git commands show a window with a progress bar in percent, which closes by itself. Clone and the upload of more files show percent too.
- Every command of the menu bar has an icon, the same as elsewhere in the app.
- Menus of the menu bar are about half as long: less frequent commands of File, Code, Navigate, Refactor, Run and Git are grouped into submenus. Shortcuts and Find Action stay the same.
- Fixed: icons of menus were not visible on macOS 27.
- Fixed: a click on the branch in the toolbar always opens a menu. While Git was busy, failed or did not answer, nothing happened, now the menu says why.

## 0.24.0 - 2026-12-29

- The app never restarts by itself for an update. A new version is downloaded and verified in the background and installed when you quit. The toolbar offers it as "MinorIDE X.Y.Z" with Restart and Update, which reopens your windows and first asks when it would end programs in the terminal, debugging or a running SQL query. After 7 days without the update a bar over the editor reminds you, once a day at most.
- Fixed: sentences in dialogs flow and wrap by the width of the window instead of each starting on a line of its own.

## 0.23.0 - 2026-12-29

- Run › Debug File, Debug Tests and Debug Test at Cursor work for JavaScript and TypeScript in Node: a script, the Vitest tests of a file or a single one, also from the gutter and in Vue files that they test. Breakpoints with conditions or messages to log, stepping by lines of the source, variables with new values and watches are the same as in a browser. Processes of Node that the program starts are debugged too, a test has no time limit, and Stop ends everything the program started. Packages installed in a container are debugged by its Node. No network port opens, on the Mac or in the container.
- Run File starts scripts in JavaScript and TypeScript, the latter by `tsx` when the project has it. Run configurations of scripts and of Vitest files can be debugged.
- Run › Stop on Exceptions, until now for PHP only, applies to JavaScript, TypeScript and Vue in Node and in a browser. The program stops at every exception that goes through the code of the project, also a caught one and one thrown in a package, so a failed test stops at its line with `expect`. Switching it takes effect in a running program.
- Watched expressions, new values and conditions and messages of breakpoints know the imported names of a file, as `expect` or `import { add as plus }`, also where Vite, webpack or the TypeScript compiler gives them other names.
- A watched expression of a script that might change something, as reading some reactive values of Vue, runs when you double-click it or choose Evaluate Anyway in its context menu, never by itself. An expression that does not end is stopped after five seconds.
- CSS classes are completed in Latte, Vue, HTML, PHP and scripts from the styles of the project: in `class`, `n:class`, `:class`, `classList.add()`, `querySelector()`, `setAttribute('class', …)` and others. ⌘-click and Jump to Definition go to the rule, from a rule to the places that use the class, and Find Usages lists both, with names put together as `btn-{$type}`. SCSS nesting with `&__title` is known, and scoped styles of a Vue component count only in it. Styles of installed npm packages count when the project imports them.
- Refactor › Rename… renames a CSS class in styles, templates, components and scripts, with a preview of every change. Names that nesting makes of it change too (`&__title` in `.card`), a scoped class only in its components, and places that only may mean the class are for you to tick.
- HTML, Latte and CSS files complete elements, attributes, properties, their values, pseudo-classes and rules, `</` offers the element to close, and Latte its `n:` attributes. After `var(` the variables of all styles of the project are offered with their values, also in Vue.
- Tables and columns are known without a connection to a database, from the SQL migrations of the project: completion, descriptions and checks in SQL, PHP, Latte and Go, rows of Nette Database with foreign keys, and the table diagram. ⌘-click on a table or column opens the migration that made or last changed it. The files are only read, so it works in Restricted Mode too. An open connection always comes first. Database › Migrations chooses another folder or turns this off.
- Database › Show Query Plan, also in the context menu, shows how SQLite, MySQL, MariaDB or PostgreSQL would run the statement at the cursor, in SQL files and in strings of PHP and Go: the order of tables, indexes and estimated rows. Larger tables that would be read whole are highlighted. The statement itself does not run.
- Git › GitHub Actions… lists the runs of the workflows of a GitHub repository, all or of the current branch, with their jobs and steps. A failed run shows its errors first and the log below, without times and colors. Places in files of the project open in the editor, also when the log has paths of the runner or a container. Failed or all jobs run again and a run can be cancelled, both only after a question. It uses the `gh` tool with its sign-in.
- After a push from the application the status bar tells how the GitHub Actions runs of the commit go. A click opens them.
- Fixed: the first row of an SQL result could be hidden under the header of the columns.
- Debug Tests of This Package is called Debug Tests.
- Fixed: names in the project tree no longer turn gray by mistake, as if Git ignored them, when the window was behind another one.
- The states of files in Git, as shown by tooltips in the project tree, on tabs and in the Git panel, are in the language of the application.
- Fixed: after an update MinorIDE opens the last project and works at once. What is new shows in a window of its own that nothing waits for.

## 0.22.0 - 2026-12-28

- Run › Debug in Browser… debugs JavaScript, TypeScript and Vue in a browser based on Chromium: breakpoints with conditions or messages to log, also in code that runs while the page loads, stepping by lines of the source, variables with new values, watches and the output of the console. Source maps lead from the running code to the files of the project. The browser starts with a profile of its own for each project and no network port opens. Restarting a page keeps the breakpoints.
- Rename and Find Usages know the fields of forms, from the template and from PHP: `addText('email')`, `{input email}`, `n:name`, `$form['email']`, `setDefaults()`, `$values->email` in handlers of `onSuccess` and the others, `getValues()`, and the property of a class that Nette fills with the values. Renaming that property changes the form too. IDs as `frm-signInForm-email` and `[name=email]` in scripts and styles are offered to tick, and places that pass all values at once, as to a database, are shown.
- Run Tests with Coverage measures Vitest too, also in a container and in Vue files, and when some tests fail. It needs `@vitest/coverage-v8` or `@vitest/coverage-istanbul` in the version of Vitest. When the project does not have it, MinorIDE offers to install it with npm, pnpm, Yarn or Bun, or to run the tests without coverage.
- Find Usages, renaming and other searches for a name go through files faster.

## 0.21.0 - 2026-12-27

- Rename and Find Usages know variables of Latte templates, from the template and from PHP: `$this->template->product`, `$this->getTemplate()->{'product'}`, `setParameters()`, values of `renderToString()`, `name:` of `{include}` and every template that reads them. Variables that only some presenters give to a layout are offered to tick.
- Variables made in a template, by `{foreach}`, `n:foreach`, `{var}`, `{capture}` or `{define}`, are renamed as far as they reach.
- Fixed: with scroll bars that macOS always shows, the list of changes in the Git panel could show and hide them without end, which took a whole processor and gigabytes of memory until the application was closed.
- Trees no longer measure all of their rows when only the panel changes its size, and the Git panel and the use of containers wait while the window is covered. Where Git is slow, the panel asks it less often while files change.
- Fixed: a template chosen by `$this->setView('default')` also knows the variables of the action that chose it.

## 0.20.0 - 2026-12-27

- Moving a file or folder in the project tree also corrects imports of scripts by names from `paths` of `tsconfig.json` (`@/api/user`), `./x.js` of `x.ts`, `./folder` of its `index.ts`, `import.meta.glob()` and the paths in `tsconfig.json` itself. Names taken over by `extends` and those from `alias` of Vite or webpack count too.
- While the TypeScript server runs, a move also corrects imports that only it can resolve, in TypeScript, JavaScript and Vue: names from `imports` of `package.json` or from settings that `tsconfig.json` takes over from a package. Imports that are understood without it keep the way they are written.
- Where Composer finds classes by their folders (PSR-4), moving or renaming a folder, or moving a file, also changes the PHP namespaces and every place that names the types: `use`, code, doc comments, NEON and Latte. The names in strings and other comments are offered to tick.
- Renaming the file of a PHP class in the project tree renames the class too, with all of its uses, as Rename in the editor does the other way round. Move… does both when the path has another folder and another name.
- Renaming the class of a Nette presenter, in the editor or by its file in the project tree, also changes links to it in templates and PHP, `'presenter' => 'Product'` of routes and the folder of its templates with the paths that lead there. Resources of permissions, links written as text and addresses are offered to tick.
- When a presenter of Nette gets another namespace, by moving its folder or by Move Class…, the module in links and routes changes too (`Admin:Product:show`), as `mapping` in the configuration says. Relative links of what moves get the module they need, and a presenter that the mapping no longer leads to is pointed out.
- A presenter in a folder of its name (`Product/ProductPresenter.php`, as Nette has it since version 3.3) is renamed together with the folder, its namespace and the classes and templates in it, whether you rename the class, the file or the folder. It works without PSR-4 too. A folder with other presenters stays, because its name is then also that of a module.
- Modules in links stay when `mapping` is set in PHP by `setMapping()`, and the preview of a move now says so.
- The Outline panel lists declarations of TypeScript, JavaScript and Vue files with functions inside of functions and stores, tests of `*.test.ts` and `*.spec.ts`, blocks, definitions and snippets of Latte templates and rules of CSS and SCSS. It needs no language server.
- Fixed: the code in `${ }` of JavaScript and TypeScript template strings is colored as code, also with other templates in it, and its brackets and quotes are paired.
- Fixed: templates in `templates` beside the folder of a presenter are found also when that folder is not named `Presenters`.

## 0.19.0 - 2026-12-26

- TypeScript and JavaScript have completion with imports, problems, quick fixes, jump to definition, usages, call hierarchy, descriptions, parameters of calls, rename, formatting and symbols in Go to Symbol, by the TypeScript server. MinorIDE installs it on request with npm into its own folder, the project does not change. It needs Node.js 22.22.2 or newer.
- The TypeScript of the project is used up to version 6. JavaScript is served in folders with `tsconfig.json` or `jsconfig.json`. The server runs only while such a file is open.
- Vue 3 components (`.vue`) are colored and have the same in the script and the template, together with components and their imports, properties, events, directives, styles and problems of the template, by the server of Vue. Formatting leaves the template as it is.
- oxlint of the project checks saved JavaScript, TypeScript and Vue files, Code › Analyze Project with oxlint checks all of them as the script in `package.json` does.
- Vitest: an arrow in the gutter runs one test or a whole `describe`, Run Tests and Run Failed Tests Again include its tests, failures are listed with their place, and Navigate › Go to Test or Tested Code knows `User.vue` and `User.test.ts`.
- oxlint and Vitest run in the Docker Compose service that mounts their folder when the packages were installed for Linux there.
- The Language Servers panel shows gopls and TypeScript, whichever is needed.
- PHP code is also checked for variables that have no value, or only in some of the branches before, unknown constants and enum cases, and for arguments and returned values of a wrong type. Only what is certain is reported.
- Calls of deprecated PHP functions, methods, classes and constants are pointed out, by `@deprecated`, `#[Deprecated]` or the selected PHP. Code that asks for the version of PHP is left alone.
- Renaming a parameter in PHP also changes it in the same method of parent and descendant classes, where it has the same place and name.
- Named arguments in NEON files change with a renamed parameter: in services, `arguments`, `setup` and decorators, also of services from other files and in chained calls. Places that do not tell which class they mean are counted and left alone, as are generated factories with a parameter of the same name.
- Renaming and Find Usages in PHP know the members named in doc comments, as in `@see Foo::bar()`, `{@see self::BAR}` or `@dataProvider rows`, and classes in `{@see Foo}` within a text.
- Between the brackets of a call through a parameter or property, PHP files show the parameters that a doc comment describes, as in `@param callable(int $id): string $run`. Properties also show those of a function assigned to them in the same class.
- Latte templates know the variables that a presenter or control gives them, by `$this->template->product = …`, `$this->getTemplate()->{'product'} = …`, `setParameters()` or a variable with the template, also in `beforeRender()` of its parents and in templates included by others. Completion and descriptions show their types, Jump to Definition goes to where they are given. `{varType}` and `{templateType}` still go first.
- Templates that PHP renders by the name of their file, as an e-mail or PDF by `$latte->renderToString($file, $values)` or a control by `setFile()`, know their variables from that code. Go to Template or Presenter leads to it, and Jump to Definition on the name of the file in PHP opens the template.
- Templates know the variables given by `{include 'file.latte', name: $value}` with their types.
- `$user`, `$presenter`, `$control`, `$form` and `$iterator` have their types in Latte templates too.
- `{form}`, `{input}`, `{label}`, `{control}` and `n:name` in Latte offer the names of forms, fields and components and lead to where they are made. Forms, components and fields that nothing makes are reported, only where all of the code that builds the form is known.
- `{include}`, `{embed}`, `{layout}`, `{import}` and `{sandbox}` in Latte offer blocks and templates. Files that do not exist and blocks that no template in reach makes are reported, unless a condition asks for them first.
- Filters that a project adds to Latte, by `addFilter()` in PHP or NEON, an extension or `#[TemplateFilter]`, are completed, lead to their function and show its description. Filters that nothing adds are reported.
- Rename works in Latte templates with a preview: blocks in the templates that share them, also in `{include}`, `{ifset}` and closing tags, snippets with `redrawControl()`, filters with the code that adds them, and files with the tags and PHP code that name them. Renaming a template in the project tree does the same.
- Renaming an action of a Nette presenter, from its method, template or a link, changes `renderShow()`, `actionShow()`, `show.latte` and the links in `n:href`, `{link}`, `link()`, `redirect()`, `setView()` and the like, together with presenters that inherit it.
- Renaming a signal of a presenter or component changes `handleDelete()` with its links `delete!`, also `grid-delete!` where the code tells the class of the component.
- Renaming a component changes `createComponentGrid()` with `{control grid}`, `{form …}`, `$this['grid']` and links to its signals, only where they mean the same component.
- Move Class and Change Signature list uncertain places too: names of the class in strings and comments, and calls on an unknown type with their new arguments.
- Local History keeps the changes of several files: renames, moved classes, changed signatures and Replace in Files. It shows their files in a tree beside the comparison, and a right click takes back or makes again a whole change, a folder or one file, also after a restart and when other places of the files changed since.
- Local History opens from the project tree too, for a file or for everything changed in a folder, and by File › Local History of Project….
- Refactor › Undo takes the last change of several files back everywhere, and ⌘Z in one of the files asks whether to undo all of them.
- Move… in the project tree, or dragging, moves a file or folder with the paths that lead to it and out of it: `{include '../row.latte'}`, `__DIR__ . '/../x.php'`, `includes` of NEON and relative imports of scripts and styles. A preview shows them first, other mentions of the path are offered to tick. Renaming a folder or file does the same, and both can be taken back as a whole.
- Local History no longer removes versions after 14 days. It takes at most 1 GB on the disk, then the oldest versions and changes go and new ones are still kept. Settings › General shows what it takes now and changes the limit (`local_history_limit` in settings.json, in megabytes). Named versions always stay.
- Quick fixes that a language server makes in several files are kept in Local History too.
- Fixed: when one of the files of a rename could not be written, the others stayed changed. Now all of them return to what they were.
- Places that may belong to a rename in PHP or Latte are listed apart with the reason, instead of only counted: members of an unknown type, links in arrays, routes, addresses such as `/product/show` and IDs such as `snippet--list` in scripts and styles. Only those that are ticked change, the others can be listed in the bottom panel. Selecting a change shows the code around it, colored and with line numbers.
- Fixed: `n:` attributes of Latte without quotes, as in `n:name=email`, and blocks made by `n:block` were not known.
- Rows are also known from methods that return only `array`, when all they return is the result of `fetchAll()` of Nette Database or `[]`.
- Run › Configurations can share a configuration with everyone who works on the project: it is saved in `.minoride/run.json`, which belongs in Git. Values of secret variables are never in it, each user enters them once and they stay in the Keychain.
- Saving a run configuration, connection or server keeps those in the file that a newer version of the application wrote.

## 0.18.0 - 2026-12-25

- An arrow in the gutter marks each test of Go, PHPUnit and Nette Tester, a click runs or debugs it. Run › Run Test at Cursor runs the one around the cursor, Run Failed Tests Again only those that failed.
- Navigate › Go to Test or Tested Code goes from a PHP or Go file to its tests and back.
- PHP code is also checked for unknown methods and properties, missing or extra arguments, variables that are never read and private members nothing uses. Only what is certain is reported: a class with magic methods, an interface or an unknown parent is left alone.
- Edit › Extend Selection (⌥↑) selects the word, string, brackets, statement and block around the cursor step by step, Shrink Selection (⌥↓) goes back.
- Other places of the name at the cursor are highlighted.
- Names of parameters stand before plain values in PHP and Go calls, and types after variables that get them from a call. They are not in the file, View › Show Hints in Code hides them.
- Code › Surround With… (⌥⌘T) puts an `if`, a loop, `try` or a function around the selected lines of PHP, Go, JavaScript, Latte and HTML.
- A dot after a PHP expression offers statements made of it: `$items.foreach`, `$user.if`, `$x.return`.
- Return after `/**` above a PHP function, or Quick Actions on its head, writes a doc comment with its parameters, return type and exceptions.
- golangci-lint checks the packages of saved Go files in trusted projects with its configuration, Code › Analyze Project with golangci-lint checks all of them.
- Run › Log at Breakpoint… writes a message with values in braces (`id = {$id}`) to the output of the debugger instead of stopping the program, in PHP and Go.
- View › Markdown Preview shows a Markdown file as a page beside the editor and follows the writing. Nothing in the page runs or loads from the web.
- Edit › Paste from History… (⇧⌘V) offers the texts copied since the start of the application. They stay in memory only.
- File › Scratch Files keeps files to try something in outside of projects. PHP and Go ones run with the tools of the project in front.
- Git › Pull Requests… lists the open pull requests of a GitHub repository with their description, changes and checks, switches to the branch of one and opens the page for a new one. It uses the `gh` tool with its sign-in. Code from a fork is checked out only after a question, as the tools of a trusted project run it.
- Git › Worktrees… lists the working copies of the repository, opens one as a project, adds and removes them.
- Run › Profile File runs a PHP file under Xdebug, or the tests and benchmarks of a Go package, and lists the functions by the time they took. A double click opens one.
- YAML and JSON files are checked as they are written: syntax, repeated keys and tabs. Compose files, GitHub workflows and actions and composer.json also for misspelled and missing keys and wrong values. Other files use the JSON Schema they name in the project.
- Types in PHP follow the templates of doc comments (`@template`, `Selection<User>`, `class-string<T>`), keys of arrays, callbacks and checks like `is_a()` and `match`, so completion, usages and rename find more.
- Statements in strings of PHP are colored as SQL, complete tables and columns of the open connection, mark names it does not know and run with ⌘↩, which asks for the values of variables and placeholders.
- The same works in strings of Go, with values for `$1` and `?`.
- `Nette\Database`: names of tables and columns are offered in `table()`, `where()`, `insert()` and at the properties of rows. The editor knows the types of columns too, also in rows of `fetch('SELECT …')`: the pointer over one describes it, a date offers its methods and `$book->author` the columns of the table its foreign key leads to. The table is found also through methods that return the rows of others and in private methods that get a row.
- ⌘+click or Jump to Definition on a table or column in SQL, in a PHP or Go string or at a row of `Nette\Database` selects it in the Database section, once its connection is open. The pointer over it shows the type and key of the column or the columns of the table.
- Names of tables and columns that the open connection does not know are underlined also in SQL files and new queries. Files that create or change tables are left out.
- Find Usages in the menu of a table or column in the Database section lists where the PHP and Go code and SQL files of the project name it.
- PHP code knows what a loop brings back from its previous round and what a branch ended by `return` leaves out, `$this` in a trait has the members of the classes that use it, and the values of `ReflectionClass::getProperties()`, `DOMNodeList`, folder iterators and the like have their types.
- Finding usages in PHP is much faster.
- Navigate › Nette Services… lists the services of a Nette application, `@name` in NEON and `getService('name')` lead to their definition and their names are completed.
- Constructors and injected properties mark a type that has no service in the container, or several of them.
- Redis and Valkey can be added in the Database section: keys in folders by their names, what is known about each (expiration, length, memory) and its content by a double click. An SQL file runs commands on them, one on a line, with names of commands and keys completed. Without allowed writes only commands that change nothing run.
- MySQL, PostgreSQL and Redis in a Docker container can be connected without publishing their port: Connect inside a Docker container in the form of the connection.
- Database › Table Diagram draws the tables of a connection with lines from foreign keys to what they refer to. Tables can be found, dragged and opened, the diagram saved as PDF.
- The description of a function, class or method built into PHP links to its page of the official manual. For functions and methods a sentence from it says what they do, also in completion.
- Descriptions under the pointer read more easily: the signature of PHP code is colored with the name in bold, a long one has a line for each parameter, the parts stand apart and tags like `@param` are colored.
- Between the brackets of a call in PHP and Latte the parameters of the function show above the caret, with the one being written in bold and what its comment says about it. The signature is colored, in Go too.
- The description in the completion list is easier to read.
- Find Usages, Rename, Change Signature, Inline Method, Safe Delete and the call hierarchy see what a trait calls on the classes that use it (`$this`, `self`, `static` and `parent`). A name that means different members in several classes stays as it is and is counted as uncertain.
- Rename of a class also changes the tags of doc comments (`@var`, `@param`, `@return`, `@throws` and others), rename of a parameter its `@param` and the named arguments of the calls (`limit: 10`), also of constructors with promoted properties. Find Usages lists classes in doc comments.
- Rename of a method or a trait changes `as` and `insteadof` in the classes that use the trait, and rename in large projects is faster.
- Call Hierarchy and Type Hierarchy also work in Go: who calls a function and what it calls, which interfaces a type satisfies and which types satisfy an interface.
- Tests, coverage and golangci-lint also find Go modules in folders of the project (`backend/go.mod`), not only in its root, and all modules of `go.work`.
- Run › Composer › Check Packages reports packages with known vulnerabilities, abandoned ones and newer versions in the Problems section, at the line of `composer.json` that requires them.
- Fixed: Test coverage with PHPUnit also works when `phpunit.xml` does not list the source files, `src` and `app` are measured then.
- Fixed: The summary of a test run separates the number of failed tests from the coverage.
- Fixed: A long text in the Problems section stays on one line.
- Fixed: Safe Delete did not tell that a private member is used by a trait from another file.

## 0.17.0 - 2026-12-24

- PHP code of a project is indexed on several processor cores.
- Find in Files reads the folders of the project only once and needs less processor time when upper and lower case do not matter.
- Search by name and symbol skips what was typed before the last letter.
- Changes of files ignored by Git, such as logs and caches, no longer start Git.
- The toolbar can be customized (View › Customize Toolbar…). Fetch is in the branch menu and Format Code in the Code menu, both can be put back into the toolbar.
- The Navigate menu tells that Shift pressed twice opens Search Everywhere.
- Add to Git in the context menu of the project tree adds a new file, or all new files of a folder, to the next commit. It is there only in a trusted project with a repository.
- The files of a project are tabs of one window. Another tab changes only the editor, the project tree, the panels and their sizes stay as they are. A file opens faster and a tab takes about 2 MB of memory instead of 35 MB. A tab can no longer be moved into a window of its own, two files side by side are in the split editor.
- Window › Show Next Tab and Show Previous Tab (⌃⇥ and ⌃⇧⇥, also ⇧⌘] and ⇧⌘[). The Window menu lists a project once.
- A tab moves to another place by dragging, also between rows. The files open in the order of the tabs after the next start.
- Run › Configurations saves runs with a name: a PHP or Go file, tests or a Composer script with arguments and environment variables. Files can be debugged with them too (⌥ in the menu). They are kept in `.minoride/local.json` outside Git and are not read in Restricted Mode. Values of secret variables are in the Keychain.
- Help describes running and debugging with run configurations and Xdebug, refactoring and hierarchies, Git with stashes, rebase and conflicts, servers, search in the project and what it leaves out.
- Interactive Rebase takes the whole history of a branch, with its first commit, when the branch has no more commits than chosen.
- Blame of an earlier version: the button Blame in the History window of a file shows the file as of the selected commit, Blame Before This Commit in the context menu of a line goes further back.
- Help describes databases, Docker, the formatting of PHP and blame.
- Refactor › Extract Constant (⌥⌘C) names the selected PHP value in its class, on request everywhere the class has the same value. Extract Property (⌥⌘F) keeps the selected expression in a property. Extract Parameter (⌥⌘P) turns it into a parameter with a default value, so the calls stay as they are, also in the methods that override it.
- Refactor › Inline Variable or Method (⌥⌘N, before Inline Variable) also puts the body of a PHP function or method where it is called, everywhere or only at the caret. The changes are shown first. The declaration goes once nothing uses it, and calls where the code could do something else stay.
- The application takes less memory: icons of the menu bar are made when it is used for the first time, and the list of files in a project keeps names without capitals only once.
- Commit with a file in conflict tells which files to resolve first. Files staged with conflict markers (`<<<<<<<`) are not committed either, and a rebase does not continue with them.
- A bar in the Git section shows a merge, rebase or cherry-pick that is not finished, with buttons to resolve the conflict or to give the whole change up.
- Pull of a branch with new commits on both sides asks whether to merge or rebase instead of failing.
- The close button of a file tab is highlighted under the mouse.
- The names of the sections in the bottom panel fill the first row before the rest goes to a second one.
- The bottom panel has no arrow for hiding at its right end. The button at the left end of the status bar, there also with the panel hidden, does it.
- Pin Enclosing Lines is gone, nothing covers the top of the text while scrolling. `sticky_lines` in settings.json is ignored.
- Run › Stop on PHP Exceptions stops a script under Xdebug where an exception or an error is thrown, a caught one too. The choice is kept for the project.
- Change Value… in the context menu of a variable in the Debug section, or a double click, gives a variable, an item of an array or a property the value of a PHP expression while the script is stopped.
- Rows opened in the variables of the Debug section stay open after a step.
- Code › Code Templates… keeps your own pieces of code. The completion offers a template by its name in files of its language, Tab then goes through its places. Code selected in the editor starts a new one.
- Run › Run Tests with Coverage marks the lines that the tests of Go, PHPUnit and Nette Tester ran or left out, and lists the files in the Tests section, the least covered first. PHP needs the PCOV or Xdebug extension. Hide Coverage removes the marks.
- Fixed: Both sides of the comparison in the Git section scroll together, sideways too, and stay on the same lines at the end of the file.
- Fixed: Stage and the space bar on several files in the Git section leave out those in conflict, which were marked as resolved. A file in conflict is staged only when it is the only one selected.
- Fixed: Every search by file name kept some memory until the application quit.
- Fixed: The list of files and the PHP index could stay outdated after more changes than the system reports one by one.
- Fixed: The first letters of the lines were hidden under the line numbers after a jump to a place in a file with lines longer than the window, and in a split editor.
- Fixed: The name of a file in the project tree got the colour of its Git state only when its row was drawn anew.
- Fixed: The system no longer offers verification codes from Messages and Mail in the editor.
- Security: gopls can open only its own pages on this Mac and pkg.go.dev in the browser.
- Fixed: Inline Variable refuses a variable whose items a `foreach` changes by reference.
- Fixed: Extract Variable refuses a reference (`&$a`), which cannot be a value.
- Fixed: Long lines in the preview of Rename, Change Signature and Move Class are cut with an ellipsis instead of running over the row below.
- Fixed: The History window of a renamed file shows the changes made before the rename too.
- Security: Text in an exported CSV that a spreadsheet would run as a formula starts with an apostrophe.
- Security: The SQL history is private from the moment it is written.
- Fixed: Pause is off while a PHP script runs, it did nothing because Xdebug cannot interrupt a script.
- Fixed: Opening a file could end the application in rare cases, when the system failed to measure a character.
- Security: An update that needs the password of an administrator is checked again right before it replaces the application. The old one comes back when the replacement fails, and the window no longer waits for the password.

## 0.16.0 - 2026-12-23

- The menu shortcuts are now the ones widespread among IDEs, among others ⌘D duplicates a line, ⌥⇧↑ and ⌥⇧↓ move it, ⌘R replaces, ⌘E shows recent files, ⌃R runs, ⌃D debugs, F8 steps over, ⌘F8 toggles a breakpoint and ⌘1 shows the sidebar. Use Selection for Find has no shortcut any more. The choice of a keymap is gone from Settings and `keymap` in settings.json is ignored.
- Control with a letter typed in the terminal goes to the shell, also when a menu command has the same shortcut.
- Settings are shorter. Wrap Lines and Pin Enclosing Lines stay in the View menu, the blame author and the detection of indentation in settings.json, and Formatting keeps the coding standard, indentation and format on save. The other properties are read from .editorconfig and settings.json as before.
- The bottom panel has fewer sections: call and type hierarchy share one, the Xdebug check is in the Debug section, Language Servers opens from View › Panels or the status bar. On a narrower window the titles stay, in two rows, icons alone only when even that does not fit.
- Fixed: The arrow of the branch button in the toolbar was black, in the dark appearance too.
- Fixed: Starting the application with options, as Xcode and its test runner do, no longer says that a file named like an option does not exist.

## 0.15.0 - 2026-12-23

- Folders in the project tree have a dot after their name when something inside them changed since the last commit, also when a file was only deleted. The dot has the colour of the change, the one of a modified file for a mixture. The numbers are in its tooltip.
- Files and folders ignored by Git have dimmed names in the project tree, by all the rules Git itself uses.
- The search leaves out `node_modules` and the packages installed by Composer also when Git does not ignore them. Completion and jumps into the packages work as before.
- A folder can be excluded from the search or included in it in the context menu of the project tree. The files of an excluded folder are not found by name or text and its PHP code is not indexed, except what Composer loads. The choice is kept in `.minoride/local.json`. The first time a notice says what else leaves the folder out and has to be acknowledged.
- Find in Folder searches also a folder that is left out of the search of the whole project.
- Fixed: A Git that does not start on this Mac, as an old one for Intel processors in `/usr/local/bin`, is skipped and the next one in PATH is used. When none starts, the Git panel says so instead of "Not a Git repository".
- Fixed: The application no longer hangs while quitting to install an update.

## 0.14.0 - 2026-12-22

- The branch menu has a submenu for every branch: switch, pull (also a branch that is not checked out), merge, rebase, rename, delete and copy the name. A click on a branch no longer switches to it at once.
- A branch Git refuses to delete because it is not merged, as after a squash merge, can be deleted after a second question that says how many commits are nowhere else.
- The branch in the toolbar gets as much room as the window has, on one line, and a clearer arrow.
- The dialogs that ask for a name have wider fields.
- Fixed: Long text in the dialogs for a new branch, a stash, a version name, cloning, databases, servers and SSH passwords, in the replacement and file mask of the project search, in watches, breakpoint conditions and the sheets of the refactorings scrolls sideways instead of wrapping out of sight.
- The buttons of the left, right and bottom panel look the same whether the panel is shown or hidden, as in other Mac applications.
- The status bar is higher and its error and warning icons are larger. The exclamation mark in them is readable, also in the list of problems and in the hover.
- The project name and its rename button are over the editor, before Back and Forward. The sidebar button stays at the edge of the sidebar, also while it slides.
- Call Hierarchy (⌃⌥H) lists who calls the PHP function or method at the caret and what it calls, level by level in the bottom panel. Calls on objects of an unknown type, or through a parent or an interface, are marked as uncertain.
- Format Code (⌥⌘L) works without a formatter: the app formats PHP files by PSR-12 itself, with the indentation of the file, also outside a project and in Restricted Mode. It changes only whitespace and the case of keywords. A project with a formatter or its configuration is formatted by that as before.
- Refactor › Inline Variable (⌥⌘N) puts the value of a PHP variable where it is used and removes the assignment. It refuses places where the value could change or run at another time.
- Refactor › Safe Delete… removes a PHP class, function, method, property or constant. It first lists the places that use it or may use it, and moves a file with nothing else in it to the Trash.
- Format › Set Up PHP Formatter… installs PHP CS Fixer or DressCode in the project with Composer and creates its configuration. It also opens when the project has a configuration but not the formatter.
- The bracket or quote at the cursor and its counterpart are highlighted.
- Fixed: Opening a file in a new tab no longer makes the toolbar, the file tabs and the project tree flicker. The tree keeps its position and the panels their size between tabs.
- Fixed: Deleting the open database, or restricting the project it belongs to, no longer quits the application.
- Fixed: Changes and blame of files with Windows line endings are shown line by line.
- Fixed: The change of a stash is readable when Git is set to always color its output.
- Fixed: Cancel ends a tool that does not react to it, and a search with a slow regular expression.
- Fixed: Removing or switching thousands of files no longer keeps the file index busy for seconds.
- Fixed: A `.minoride/.gitignore` that is not in UTF-8 is left as it is.
- Security: Programs in the terminal get no open files, pipes or connections of the application.
- Security: The terminal does not accept control characters disguised as longer UTF-8 sequences.
- Security: The debugger refuses a connection that does not speak the protocol of Xdebug before it fills the memory.
- Files on a server can be edited: a double click in the Server section opens a local copy, Save keeps changes in it and the Upload button above the editor sends them. Changes not uploaded survive a quit.
- An upload never overwrites a change made on the server meanwhile. A comparison opens instead, with both changes put together in a text that can be edited, and the check is repeated when it is uploaded.
- File › Upload to Server… uploads a file of the project to its place on the open server, after showing what differs there.
- Git › Upload Changed Files… and the button in Repository History compare the changed files, or those of a commit, with the server and upload the chosen ones at once. A file with a change on the server that is not in Git is marked and opens a comparison before it is replaced. Nothing is deleted on the server.
- Single lines can go into a commit: in the Git section a changed place with more lines has a check box beside each of them. A click with Shift takes all lines from the last clicked one.
- The name in a file tab and in the project tree has the colour of the Git section when the file differs from the last commit: blue for a changed file, green for an added one, red for one not in Git yet.
- Fixed: No empty square where two always visible scroll bars meet. The list of changes in the Git section follows the setting of the system for showing scroll bars.
- Search Everywhere also finds text in the files of the project. A found line and a symbol show their code with the line before and after.
- Search Everywhere, Open Quickly, Go to Symbol and Find Action have a smaller search field and one line per result, so more of them fit. The keys that work there are listed at the bottom. The panel can be dragged and opens where it was left.
- Quitting asks about files of servers with changes that are not uploaded.
- Fixed: An upload broken in the middle could replace the file on the server with a part of it.
- The section buttons of the bottom and right panel are larger, and the terminal tabs, the button adding one and the file tabs have the same height.
- The Window menu and the menu of the Dock icon list every project once, with the file in front, not all its open files.
- The menus are sorted by what they do. The new Code menu has completion, comments, lines, formatting and PHPStan, View › Panels opens every section of the bottom and right panel, and longer menus are divided into groups. Every command and shortcut is kept.
- Fixed: The Run menu, debugging, cloning and the file history of Git were in English in every language.
- A click on the Terminal section of the bottom panel puts the cursor into the terminal.

## 0.13.0 - 2026-12-22

- The toolbar of a project window has Back, Forward, the Git branch, Run File, Run Tests, Fetch, Pull, Push, Commit, Format Code and Find. Pull and Push show the number of commits waiting.
- The status bar shows a clickable path to the file, class and function at the cursor on the left, and problems, position, language and format on the right.
- The language of a file can be changed in the status bar, for that file or for every file with its extension.
- A right click on a line number copies the file path with the line number.
- The line number column is only as wide as the line numbers need.
- The toolbar above the sidebar shows the project name instead of the file name, and the sidebar is never narrower than the buttons above it.
- Clone, Fetch, Pull and Push ask about the key of an SSH server not in `known_hosts` yet and add it once confirmed.
- Fixed: A maximized window is maximized again after restarting the application.
- Fixed: The window list of the Dock and the Window menu shows the project name before the file name.
- Fixed: The problem icons of the status bar show their exclamation mark, and errors use one instead of a cross.

## 0.12.0 - 2026-12-21

- Git › Remotes… edits the name and the address of a remote, in a smaller window.
- Git › Remotes… asks about the key of an SSH server not in `known_hosts` yet and adds it once confirmed.
- Git › Remotes… saves a new or changed address only when its server answers, and shows the favicon of each server.
- Menus, context menus, the buttons of the Git section and empty panels have icons.

## 0.11.1 - 2026-12-21

- Fixed: in a Git worktree or submodule the Git section did not notice `git add` or a commit made outside the application, so an added file stayed among the unversioned ones.
- Fixed: Git › Push To… pushed to another branch when the offered name had accents or characters like `#`.

## 0.11.0 - 2026-12-21

- Git › Push To… pushes the current branch to a chosen remote and branch, and can set it as the upstream.
- Push has the shortcut ⇧⌘K in the standard keymap too.
- A branch name pasted into New Branch loses its trailing hyphens at once.
- Git › Remotes… lists the remotes of the repository with their addresses, adds one and removes one.

## 0.10.0 - 2026-12-20

- Git › Annotate with Git Blame adds a column left of the line numbers with the author and date of the commit that last changed each line. Settings choose the name, the email or both.
- Search Everywhere (Shift twice, or Navigate) looks for files, symbols and menu commands at once, with tabs for each and one ranking.
- Type Hierarchy (⌃H) lists the parents and the descendants of the PHP type at the caret in the bottom panel.
- PHP debugging with Xdebug 3 and an own DBGp client: Debug File starts PHP with Xdebug pointed at the IDE, Listen for Xdebug Connections waits for scripts started elsewhere, and a Compose service of the project works too. Breakpoints with conditions, stepping, the stack, variables and watches share the panel with the Go debugger.
- The Xdebug section of the bottom panel checks PHP, the extension, the port and the connection from PHP, and offers the settings to copy.
- Settings › General can switch the menu shortcuts to those of PhpStorm.

## 0.9.1 - 2026-12-20

- Fixed: opening a folder, a file or a cloned repository works again, in 0.9.0 the project window did not appear.

## 0.9.0 - 2026-12-19

- The right panel has the same sidebar look as the left one, opaque and without the line at its left edge.
- The file list of the Git panel is resized by dragging its right edge.
- The preview of a file in the Git panel opens in a separate window with the last commit and the current working file side by side.
- Arrows in the preview jump to the previous and the next change and are dimmed where they would not move.
- Remove All takes every file out of the next commit, Include All is translated.
- Fetch, Pull and Push have icons.
- Fixed: the database tree no longer starts under an empty line below the buttons.

## 0.8.0 - 2026-12-17

- File tabs sit above the editor and continue on further rows instead of shortening and hiding names. The side panels keep their full height.
- A right click on a tab closes it or all tabs without unsaved changes, a middle click closes it too.
## 0.7.0 - 2026-12-17

- Fixed: with two or more tabs the right panel no longer starts lower than the editor.
- The project tree scrolls sideways when a name does not fit, instead of shortening it.
- Saved databases and servers are chosen in a pop-up at the top of their section, with a button adding another. The settings of the chosen one open with the gear button next to the other actions.
- The sheet of a saved connection has a red Remove button, its Cancel button is now Close and Test Connection sits under the fields, below its result.
- The Database and Server switch of the right panel is at its left edge. The arrow hiding the panel is gone, its toolbar button stays.
- The database or server chosen last time is opened again when its section is shown in a trusted project. A production one is only preselected.
- The window after an update lists what is new as bullets and is twice as wide.
- The action buttons of the Database and Server sections are smaller, so their highlight fits them.

## 0.6.0 - 2026-12-17

- Terminal tabs have a new look: each tab has its own close button shown under the mouse, and a blue button after the last tab opens a new one.
- The Database and Server sections have a blue Add button above the list and a trash button on the row under the mouse. The wording says that only the connection saved in MinorIDE is removed, not the database or the server.
- Closing the tab of a running command from the Run menu asks first, and a middle click closes a terminal tab.
- The Git section compares a file in two columns with check boxes for single changed places, and the right column is an editor of the file. The "Include Parts in Commit" window is gone.
- Untracked files wait unchecked in a collapsed group of their own, modified files are blue, added ones green, deleted ones grey, untracked ones red and conflicted ones orange, and Stage All leaves untracked files out. Comparisons no longer show "+" and "-".
- The editor no longer adds closing brackets and quotes on its own.
- Counts beside names say what they count, such as "2 files". The branch in the status bar shows that it opens a menu.
- The New Branch dialog is translated and turns typed or pasted text into a name Git accepts.
- An open file keeps its own indentation, project settings and ".editorconfig" now apply to new files. Choosing another indentation asks whether to reformat the whole file.
- Fixed: indentation is detected in short files too, and changing the number of spaces reformats by the old width and leaves strings alone.
- Fixed: Return in the middle of a line no longer carries spaces over and indents after a bracket followed by a comment.
- Fixed: the find field shows a text of several lines as several lines.
- Fixed: accepting a completion can no longer remove text of another line.

## 0.5.0 - 2026-12-16

- The project, database and server trees share one row size: the project tree has higher rows and larger icons, the database and server trees have less space between rows.
- Updates work when the app folder is read-only for the user: the update installs into ~/Applications, and only if that fails the administrator password is asked. Settings show the available version.

## 0.4.13 - 2026-12-15

- Servers: FTPS is removed, only SSH and SFTP remain. A saved FTPS server is dropped from the list, and one unreadable saved item no longer hides all the others.
- Servers: file names with line breaks are listed correctly, commands run in a POSIX shell even when the account uses fish, an upload goes through a temporary file so a broken one leaves the file as it was, and rsync with deleting asks first. Only one sign-in happens when several actions need the connection again, and a double click on a folder opens it.
- Servers: the Server section shows the files of the open SSH or SFTP server as a tree. A server's local folder maps to its remote folder, so a file can be compared with its local copy, downloaded or uploaded, and a folder synchronized with rsync (preview first) in a terminal tab. Uploads to a production server ask first.
- Servers: a new SSH kind with keep-alive in seconds and a remote folder, and an SFTP server can use the login of a saved SSH server. Test Connection signs in and checks the folder, and Open in Terminal starts a shell on the server in that folder.
- An SQL editor has a header with the connection, Run and Stop buttons with labels, History, and the outcome of the last statement (a green check with the row count and time, or the error). A new SQL tab is called SQL Console, and choosing a connection in the header opens it, so completion knows its tables.
- The database panel has taller rows, larger coloured icons and larger buttons, and the right panel has the sidebar's material and a clear line at its edge.
- After a restart for an update the app says that it was updated, and a failed automatic update is reported once instead of only in Settings.

## 0.4.12 - 2026-12-13

- Security: a huge `max_line_length` in `.editorconfig` or project settings and a huge tab stop number from a crafted `@method` comment can no longer crash the app.
- Security: Change Signature no longer crashes on services in a NEON file that refer to each other, on repeated `@param` tags of one variable or on a declaration with a repeated parameter name.
- Security: a crafted `.editorconfig` with many braces can no longer freeze the app, and Replace in Files no longer writes through a link to a file outside the project. Searching an edited file with a very long line no longer crashes the app.
- Security: Docker Build now asks before a build that reads folders outside the project or uses the SSH keys, like Up does. The question also covers privileged lifecycle hooks and builds, build entitlements and host network, device rules and volumes of other containers, and lists every such setting.
- Security: Git no longer runs in a repository around the trusted project or outside it (Blame, History and Compare With Branch only for files in the project), ignores a repository's `core.fsmonitor` and bare layouts, and Clone refuses hidden folder names such as `.git`. Discard Changes can no longer reach outside the repository through a link or a crafted file name. A commit with an odd author name is no longer dropped from history or by Interactive Rebase, and huge `.gitignore` files or unclosed brackets in `.git/info/exclude` cannot exhaust memory or freeze the app.
- Security: a repository cloned where a trusted folder was before opens in Restricted Mode. A crafted `.minoride/settings.json` or `.editorconfig` can no longer crash or freeze the app, and neither can opening a link to a device or a named pipe.
- Fixed: an app that cannot replace itself no longer opens the release page at every update check, only when you install the update.
- Fixed: choosing a place in the menu of usages (a middle click or ⌘ click on a declaration) did nothing instead of opening it, and could crash the app.
- Fixed: opening a file could push the right panel out of the window. The sections of the bottom panel show icons only when their titles do not fit.
- The last project is reopened at launch, Settings › General switches it off.
- The name of the file, the Rename Project button and the sidebar button are together at the left of the toolbar.
- The SQL section says what is missing instead of showing an empty grid.
- Refactor › Quick Actions (⌥↩) works in PHP files: it imports an unknown class, removes an unused import, and in a class generates the constructor, getters and setters and the methods its interfaces and abstract parents require.
- Messages, syntax errors, statuses and descriptions are translated in every language. Git and debugger commands stay in English.
- Security: the SQL history no longer keeps statements that may set a password, and its file is readable only by the user. Git windows close when a project returns to Restricted Mode, and Git history, blame and branch comparison check trust themselves.
- Security: a hostile database server can no longer crash the app with short schema rows or huge row counts, a hostile SQL script no longer freezes it with endless semicolons in a comment or a long `DELIMITER`, endless terminal output can no longer fill the memory with one escape sequence, and ⌘-click ignores links that contain hidden text. PHP CS Fixer in a container cannot make the app read a file through a link.
- Navigate › Go to Symbol (⌥⌘O) finds PHP classes, functions and members (`Class::method` narrows to one class) and Go symbols. Help › Find Action (⇧⌘A) runs any menu command by its name.

## 0.4.10 - 2026-12-10

- Diffs show line numbers, mark the changed words of a line and give only the name of a file instead of its technical header.
- The Git panel can show the changes of a file side by side.
- Navigate › Go to Line… (⌘L).
- In the status bar a click on the branch opens the branch menu, a click on the cursor position jumps to a line, errors and warnings are counted and open the Problems section, and Restricted Mode is on the left in orange.
- Diffs mark added and removed lines with a green or red row across the whole width, the same in the Git panel, history, stash, rebase, cherry-pick and comparisons.
- Fixed: a list in a commit message was colored as removed lines.
- Fixed: the language, line endings, indentation and encoding in the status bar are aligned to the right.
- All lists have the same row height and font size, the project tree has slightly taller rows.
- The database tree shows Indexes, Foreign Keys and Triggers of a table also when there are none, and marks the columns of a foreign key.
- Files have an icon by their type in the project tree, the Git panel, search results, problems, usages and Open Quickly.
- Git history of a file and of the repository is no longer limited to 300 commits, older ones load when the list is scrolled to its end.
- Fixed: comparing two very different large files could take gigabytes of memory.

## 0.4.9 - 2026-12-10

- Latte: links (`n:href`, `{link}`, `{plink}`) to an unknown presenter, to an action with neither a method nor a template, or to a signal without a `handle` method are marked as warnings. Layouts, variables and components are not judged.
- Git › Repository History… lists all the commits of the repository with the change of the selected one.
- Include Parts in Commit: a hunk with several groups of changes can be split into smaller parts, each staged on its own.
- Git › Interactive Rebase… rearranges the last commits of the branch: reorder them and pick, reword, squash, fixup or drop each one. A history with merge commits is refused, rewriting pushed commits is warned about, a conflict is handled by the same Continue, Skip and Abort of the branch menu. The old state stays reachable through ORIG_HEAD and the reflog.
- Fixed: Include Parts in Commit showed a short list at the bottom of its window.

## 0.4.8 - 2026-12-09

- Fixed: the project window layout (sidebar, editor, right panel, bottom panel) was stacked vertically since 0.4.6. Saved divider positions are reset.

## 0.4.7 - 2026-12-09

- The automatic update check runs every hour instead of every 24 hours.
- Fixed: a file is opened in the nested project that contains it, not in the outer one.
- File reads are hardened against truncation and special files, saves are flushed, stash refs and terminal titles are checked more strictly.

## 0.4.6 - 2026-12-08

- Settings › Updates: the last check time is also updated when the check fails, and the reason is shown in red.

- The database panel groups tables and views. A table lists its columns, indexes, foreign keys and triggers. Long names scroll sideways instead of wrapping, rows are larger and more spaced.
- The Test Connection result has a green check or a red cross.
- Query results have grid lines between columns and a frame. The dividers of the window are easier to see. Sizes of the file tree, the database tree and result grids come from the shared MinorUI package.

## 0.4.5 - 2026-12-08

- Fixed: an app that macOS runs from a temporary read-only copy (the quarantine mark was not removed) can now update. Settings › Updates offers to remove the quarantine mark and restart.

## 0.4.4 - 2026-12-08

- The database form has a Test Connection button that connects with the entered details without saving.
- Fixed: the fields of the database and server forms no longer shrink when text is typed. A refused connection says that the server refused it instead of a system error.

## 0.4.3 - 2026-12-07

- A project can be renamed with the pencil button in the toolbar. A folder opened without a file is named after the folder instead of Untitled.
- Update downloads show their progress.
- Large files open faster and search results are grouped faster.
- Fixed: the app no longer alerts about missing files at launch (files deleted since the last session, Xcode launch arguments).
- Security: definitions, navigation, code actions and reload read project files with a size and type limit, like the rest of the app.

## 0.4.2 - 2026-12-07

- The Updates tab is the same in every Minor app (automatic updates switch, current version, last check, check-and-update button).

## 0.4.1 - 2026-12-06

- Fixed: Git commits that were already cherry-picked are no longer listed as missing on the current branch. The releases 0.3.0 and 0.4.0 were never published because of the test for this.

## 0.4.0 - 2026-12-06

- Updates are installed automatically (the app restarts), but only when there are no unsaved documents. An app that runs from a temporary read-only copy now says how to fix it instead of opening GitHub.
- SQL: files complete tables after FROM and JOIN, the columns of a table or alias after a dot, and else the columns of the statement, tables and keywords. Names come from the chosen connection once it is open, without it only keywords are offered.
- SQL: Database › SQL History… lists the statements run in the project (the last 200, newest first) to search, copy or open in a new query. Statements of production connections and the rows read to edit a table are not kept.
- Git: the context menu of a changed file has Include Parts in Commit…, a window with the hunks of the file to include in the commit or remove from it one at a time.

## 0.3.0 - 2026-12-06

- Change Signature: Refactor › Change Signature… edits the parameter list of a PHP function, method or constructor as text and rewrites the declaration, the overriding methods (they keep their own types), the `@param` lines and every call that certainly means it, named arguments included. A parameter keeps its arguments while it keeps its variable, new ones need a default value, removed ones must be unused in the body. Unpacked and first-class calls stay right when parameters are only appended, otherwise they are refused, as are magic methods, variadic parameters, constructors with subclasses and dropped or reordered arguments that call something. Calls in Latte templates and `Class(…)` or `Class::method(…)` entities and `setup:` calls in NEON files are rewritten too, the class of a `setup` call is taken from the `factory`, `create`, `class` or `type` of its service (also written in braces or after a dash), of the service it `extends`, of the class a `decorator` is for or of what a `@service::method` or a factory interface creates, and without any of them the call is changed when no other method has that name. A comment between the items of a list or call stops the change, a changed order of promoted parameters is reported. A call on a type that is not known is changed when no other method has that name, no class of the project or its packages has a `__call` that does more with the name than call it or report it (the one of `Nette\SmartObject` is ignored except for names starting with `on`) and the number of arguments fits, otherwise it is listed by file and line to check by hand, as are names in strings. Calls inside calls are rewritten together. Types and defaults that other files would read differently must be written with a leading backslash.

- Move Class: Refactor › Move Class… changes the namespace of a PHP class, interface, trait or enum and moves its file to the matching Composer PSR-4 folder. Imports, fully qualified names and NEON files are rewritten, files in the old namespace get a `use`, and the moved file keeps the meaning of its own names. Strings, comments and doc tags are not changed, their number is shown. The file must declare only that type.

- Extract Variable: Refactor › Extract Variable (⌥⌘V) moves the selected PHP expression into a new variable assigned before its statement. Expressions that may not run every time, run on every loop pass, are assigned to or have side effects are refused.

- Bookmarks: Navigate › Toggle Bookmark (⌘F3) marks a line of a project file, F3 and ⇧F3 jump to the next or previous one, also into other files, Show Bookmarks lists them in the bottom panel. They follow edits and are kept per project.

- TODO: Navigate › Show TODOs searches the project for TODO, FIXME, HACK and XXX markers in the Search section.

- Outline: Navigate › Show Outline lists the classes, functions, methods and constants of the open PHP or Go file in the bottom panel, with a jump to the declaration.

- Git: Rebase onto in the branch menu replays the current branch on top of another local branch, with a warning when it rewrites commits already on the remote. An open rebase can be continued, skipped or aborted from the same menu.

- Git: Cherry-Pick… lists the commits of another local branch that this one does not have and takes the chosen ones over, oldest first. A conflict leaves the cherry-pick open, the branch menu can abort it.

- Git: Stash Changes… puts the local changes aside (optionally with untracked files) and Stashes… lists them with their changes, to apply, pop or drop.

- Git: a conflicted file opens (double click, or Resolve Conflict… in the context menu) in three columns, ours, the result and theirs. Each conflict takes one side or both, and Resolve and Stage writes the file and adds it. Binary files and files deleted on one side can keep one side whole.

- Local History: a version can be named and is then kept for good. File › Restore Deleted Files… lists the project’s files that are gone from disk but have a saved version (14 days) and restores them.

- File › Compare Folders… lists the files that differ between two folders (changed, only in one of them). A double click on a changed file opens it side by side.

- Compare With File… (File menu) and Compare With Branch… (Git menu) show the editor’s text against another file or the same file in a branch. Local History has a Side by Side button for the selected version.

- Compare with the file on disk (and the Git diff) shows the two versions side by side, with the changed words marked and arrows between the columns that put the old lines back into the editor. The titlebar jumps to the previous and next change.

## 0.2.0 - 2026-12-05

- Database: rows of a table opened from the schema can be edited in the grid (cells, new and deleted rows). The statements are shown first and run in one transaction, values are written as hexadecimal text. Needs a primary key and a connection that allows writing.
- Database: the rows of a result can be exported as CSV or JSON from the result’s context menu.
- PHP: `define('NAME', ...)` declares a constant, `instanceof` checks, `assert` and an early `return` or `throw` narrow the type of a variable, and an assignment in a branch, loop or `try` adds its type to the earlier ones instead of replacing them.
- The Help book has a search index in every language, built into the app by a build phase.
- Git: merging a branch into the current one, deleting a merged local branch and aborting an open merge, all from the branch menu.
- Git: the history of the open file with the change of each commit, and blame (who last changed each line), both in the Git menu.
- The terminal is the app's own (`Features/Terminal`), SwiftTerm is no longer a dependency. Text is wrapped again when the width changes and the cursor blinks. Output of a program is read in batches and the reading pauses while the app is behind. Pasted text is stripped of control characters, mouse reporting, bracketed paste, input methods and ⌘+click on web and mail links are supported.

## 0.1.0 - 2026-12-04

- German, Spanish, French, Japanese and Polish translations of the app and its Help book.
- minor-swift-core 0.1.6: the updater installs only an asset from the repository's GitHub release downloads and removes a failed download.
- Security: Docker Up also warns about a Compose `provider` program, a build reading folders outside the project or using the SSH agent. Service names are passed to `docker compose` after `--`.
- Security: project files (`.gitignore`, `.editorconfig`, `.git/HEAD`, `composer.json`, `go.mod`, `local.json`) are read only when they are regular files within a size limit, a link to a device or a FIFO no longer hangs or fills the memory.
- Go debugger (Delve): breakpoints in the gutter, debugging a program or a package's tests, stepping, frames, variables and output in the Debug panel.
- Go debugger: conditional breakpoints, watched expressions, goroutines, debugging the test or subtest at the cursor and program arguments. Arguments for tests too. Secrets, and arguments marked not to be remembered, are not stored.
- Migration to the Minor common base: Xcode project with `Config/*.xcconfig`, MinorKeychain, MinorUpdater, SwiftTerm, XCTest, SwiftLint `--strict` in CI.
- Full-text PHP tokenizer (`Core/PHP`) for the upcoming parser. The highlighter knows `die`, `__halt_compiler` and magic constants.
- PHP parser: declarations, statements, expressions and string interpolation with error recovery into a flat syntax tree.
- PHP jump to definition (⌘B, ⌘+click) for classes, functions, constants and members of statically known classes.
- PHP documentation on hover and F1: signature and doc comment of the same names.
- PHP find usages (⌥F7, ⌘+click on a declaration) of local variables, and in the project's files of classes, functions, constants and members of statically known classes.
- PHP rename (⇧F6) with a preview: local variables, and the project's classes, functions, constants and members, including overriding and implemented ones, a class file named after the class is renamed with it. Doc comments, strings and uncertain places stay unchanged.
- PHP completion of members of statically known classes, variables, and class, function and constant names with `use` imports.
- PHP types from declarations, PHPDoc (`@var`, `@param`, `@return`, `@property`, `@method`) and assignments: members are completed and found through variables, properties and call chains.
- NEON syntax errors, also in Restricted Mode.
- Class names in NEON files: jump to definition, find usages and rename together with PHP code. Unknown classes are reported in a trusted project.
- Latte: tags that do not pair are reported. Jump to included files, blocks, and linked presenter actions and signals; **Navigate › Go to Template or Presenter** (⌃⌘P).
- Latte: completion of variables, members, filters, classes and functions, jump to definition (local variables too) and hover typed by `{varType}`, `{templateType}`, `{var}`, `{default}`, `{parameters}` and `{define}`. Find Usages and Rename cover templates.
- PHP problems from the index: unused imports, and classes and functions declared neither in the project, its packages nor PHP (the latter only in a trusted project).
- PHPStan: in a trusted project with a PHPStan configuration, saved files are analysed with the project’s or the installed PHPStan; **Navigate › Analyze Project with PHPStan** analyses the whole project. Findings show in the editor and in Problems.
- Security: programs in the terminal cannot use the clipboard and open only web and mail links. Clone refuses passwords in addresses and unencrypted protocols. Project passwords have their own Keychain accounts. Gopls is installed in a pinned version.
- Fixed: replace in files could damage files their encoding cannot hold. Some ignore patterns froze the app, a malformed language server message crashed it, PHP rename could write through a link out of the project. Installing an update with unsaved files.
- Toolchains: **File › Toolchains…** chooses the installed PHP and Go of a trusted project.
- Fixed: restarting gopls by hand counted as a crash, and its messages appeared twice in the log.
- SwiftTerm updated to 1.99.4.
- **Run** menu in a trusted project: Run File (⌘R), Run Tests (⌘U), Test This File (⌃⌘U), Run Again (⌃⌘R) and Composer, with `go`, PHPUnit and Nette Tester in terminal tabs. Edited files of the project are saved first. Failed tests are listed in the bottom panel, which opens on a failure, with a jump to the failing line.
- **Git** (⌘K) in a trusted project: changed files in the bottom panel, compared with the last commit, included in the commit by whole files, commit and amend, and discard, which moves the current version to the Trash. Branches can be switched and created, and the **Git** menu fetches, pulls (fast-forward only) and pushes (never by force, a new branch is published).
- **Docker** in a trusted project: the services of the Compose file in the bottom panel, with up (warning about access to the Mac), stop, restart, down without removing volumes, build, logs and a shell in terminal tabs. All containers and images of the engine are listed with resource use. Removal asks first, never takes volumes and never forces an image away.
- PHP in a Compose service: **File › Toolchains…** can run PHP files, tests, Composer, PHPStan and the built-in declarations in a container.
- **SQLite** databases: tables and columns in the right panel; **Database** menu with a new SQL query and Run SQL Statement (⌘↩), results in the bottom panel. Production connections are read only until writing is allowed.
- SQLite: **New…** creates an empty database, the number of rows read can be chosen, and each project remembers its chosen connection.
- **MySQL** and **MariaDB** databases through an own client with verified TLS (not required for `localhost` without a CA file), the same tables, queries and read-only protection of production connections.
- **PostgreSQL** databases with the same TLS rules and `SCRAM-SHA-256` sign-in. Read-only connections run every statement in a read-only transaction.
- Database connections through an SSH tunnel: host key confirmation, passwords and passphrases remembered in the Keychain on request, an optional SSH port.
- Lower memory use at rest: a space-efficient allocator mode, and the panels and the find bar are built when first shown. Tests no longer touch the application data of the user.
- PHP formatting in a trusted project by DressCode or PHP CS Fixer: **Reformat Code** (⌥⌘L) and format on save by the project’s configuration, ⌥⌘L without one by PSR-12.
- Temporary files left by a crash and PHP declarations unused for 30 days are removed at launch and daily.
