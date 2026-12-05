# MinorIDE

Nativní IDE pro PHP a Go na macOS (Apple Silicon), celé ve Swiftu. Popis, architektura a rozhodnutí: `README.md`; pravidla pro přispěvatele: `CONTRIBUTING.md`; bezpečnostní model: `SECURITY.md`. Další dokumenty neexistují (historie je v gitu).

## Příkazy
- Test: `xcodebuild test -scheme MinorIDE -destination 'platform=macOS,arch=arm64'`; `swiftlint lint --strict` musí být čistý (CI vynucuje)
- Build: `xcodebuild -scheme MinorIDE -destination 'platform=macOS,arch=arm64' build`; Release s `CODE_SIGNING_ALLOWED=NO`
- `Tools/l10n.sh generate` po změně `Resources/Localization/en-US.json` (validaci hlídá `ToolingTests`)
- Push: `git -c credential.helper= -c credential.helper='!gh auth git-credential' push`

## Pravidla
- Pravidla kódu, závislostí, lokalizace, HIG a výkonu jsou v `CONTRIBUTING.md`, bezpečnost v `SECURITY.md`. Zde jen to, co z nich přímo nevyplývá:
- Žádná nová závislost bez souhlasu. Povolené: jen `minor-swift-core`. Stuby PHP přes Reflection z vybraného PHP.
- Neznámý projekt = Omezený režim (žádné nástroje, Git, gopls, Composer, Docker, debugger z projektu); hesla jen v Klíčence, nikdy v argumentech, prostředí ani logu.
- Když se rozhodnutí z README („Design decisions“) ukáže jako špatné, zastav a popiš varianty; technologii neměň sám.
- Kód, komentáře a dokumentace anglicky; tento soubor a odpovědi česky. Žádná zmínka o konkurenčních IDE.
- Implementuj sám, bez delegace na Sonnet subagenta.
- GUI: aplikace spuštěná z mého shellu nedostává vstup; ruční test nech na uživateli (spuštění z Finderu). `--snapshot` nevidí chyby vrstev, ověřuj složené okno.
- Dokumentaci neprodukuj navíc: README/CONTRIBUTING/SECURITY/CHANGELOG, postup vydání jen v README.

## Workflow
Po dokončeném bloku aktualizuj „Pracovní pozici“ níže, commitni a řekni uživateli, že může vyčistit kontext. Na „pokračuj“ čti pozici a jeď podle „Next“.

## Pracovní pozice (aktualizováno 2026-12-04)
Hotové funkce jsou v `README.md` a `CHANGELOG.md`; zde jen to, co z nich ani z kódu nevyplývá.

- **GUI:** nic z funkcí nebylo ručně zkoušené (seznam pro ruční test je v lokálním `TESTING.local.md`). Ověřeno jen testy a vykreslením: reporty testů, CLI vrstva Dockeru (Colima), Delve, MySQL/MariaDB 11/12, PostgreSQL 17, SSH tunel proti místnímu `sshd`, formátovače proti skutečným nástrojům (PHP v kontejneru jen náhradním skriptem).
- **Testy s cizími službami** se bez proměnné přeskočí: `TEST_RUNNER_MINORIDE_MYSQL`, `_POSTGRES`, `_SSH`, `_DELVE` (absolutní cesta k `dlv`), `_FORMATTERS` (složka s Composer instalacemi `fixer` a `dress`); formát je v souborech testů.
- **Rozhodnuto:** `localhost` bez CA se u MySQL/PostgreSQL neověřuje (ani přes SSH tunel); PHP aplikace nestahuje, jen nabízí `brew install php`; formátování jen DressCode a PHP CS Fixer (vlastní odsazení ani `ecs` ne); formuláře DB a serverů zůstávají a nástroje dostávají prostředí aplikace; produkční DB jen pro čtení, odemčení ručně na sezení; debugger jen Go (Xdebug až po vydání), volání funkcí ve výrazech odmítnuté.
- **Chybí:** Git: mazání větví, merge/rebase, historie, blame, zahrnutí po částech souboru. Docker: `docker build` mimo Compose, kód zkopírovaný v obrazu bez mountu, ukončení procesu v kontejneru po zrušení (po pádu může v kontejneru zůstat report testů v `/tmp`). DB: editace dat, export, doplňování v SQL, historie. PHP: `define()` se neindexuje, bez sledování toku a `instanceof`. Go testy jen s `go.mod` v kořeni. Toolchainy neplatí pro terminál.
- **Terminál:** vlastní (`Features/Terminal`: `TerminalScreen` mřížka, `TerminalParser` xterm sekvence, `TerminalProcess` PTY, `TerminalView` kreslení a vstup), bez SwiftTermu. Reflow při změně šířky a blikání kurzoru jsou. Neumí: OSC 52/8, grafiku (Sixel/Kitty), kitty klávesnici, hledání v terminálu, grafémové shluky mimo ZWJ, myš 1003 (bere se jako 1002). Vyhlazování písma jako v editoru (`EditorView.smoothFonts`). Ručně nezkoušeno.
- **Bezpečnostní audit** (`novami/minor-ide#54`, merged): procesy jdou přes `ToolProcess` s kontrolou důvěry, tajemství jen v Klíčence a rourách. Opraveno: soubory projektu se čtou přes `BoundedRead` (symlink na `/dev/zero` či FIFO dřív blokoval); Docker Up varuje i před `provider`, buildem mimo projekt a `build.ssh`, názvy služeb jdou za `--`. Updater v `minor-swift-core` 0.1.6 (merged, MinorIDE na něm běží): stahuje jen z `github.com/<repo>/releases/download/`, neúspěšný staging maže; naostro nezkoušeno. Neauditováno: `MinorKeychain`, release.
- **Next:** ruční test funkcí z Finderu (je na uživateli), pak druhý release k ověření updateru. Nová práce na větvi z `main`; hotovou větev pushnout, otevřít PR a po zeleném CI mergnout bez ptaní.
- **CI (2026-12-04):** test job je přímo v `ci.yml` (ne sdílený z `minor-swift-core`), jmenuje se `test / xctest` kvůli rulesetu. PR jen s `*.md` nic nespouští, PR jen s jazyky/Help jen `l10n.sh validate`, jinak plný build. Main po mergi se netestuje, plný běh v noci (plní cache DerivedData) a při tagu. Testy GUI bez skutečného okna a popoveru (na CI zabíjely proces testů).
- **Otevřené:** release 0.1.0 (2026-12-04) je podepsaný a notarizovaný, secrets jsou nastavené, instalace ověřená ručně (běžný dotaz Gatekeeperu u stažené aplikace); neověřeno: updater nad novějším releasem; Help book bez vyhledávacích indexů; `BudgetBenchmarkTests` neběží v CI (paměť v klidu 2026-12-01: 44,7 MB s `MallocSpaceEfficient` z `LSEnvironment` a líně stavěnými panely); Release testy bez vývojářského týmu chtějí `CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM= ENABLE_HARDENED_RUNTIME=NO`; testy mají vlastní dočasnou složku dat (`AppData`), UserDefaults a cache stubů sdílejí se skutečnou aplikací; nerozhodnuto: String Catalogs místo vlastní lokalizace.
- **Prostředí:** Xcode 26.
