# MinorIDE

Nativní IDE pro PHP a Go na macOS (Apple Silicon), celé ve Swiftu. Popis, architektura a rozhodnutí: `README.md`; pravidla pro přispěvatele: `CONTRIBUTING.md`; bezpečnostní model: `SECURITY.md`. Další dokumenty neexistují (historie je v gitu).

## Příkazy
- Test: `xcodebuild test -scheme MinorIDE -destination 'platform=macOS,arch=arm64'` (nedůvěřuje-li Xcode pluginu SwiftTermu, přidej `-skipPackagePluginValidation`); `swiftlint lint --strict` musí být čistý (CI vynucuje)
- Build: `xcodebuild -scheme MinorIDE -destination 'platform=macOS,arch=arm64' build`; Release s `CODE_SIGNING_ALLOWED=NO`
- `Tools/l10n.sh generate` po změně `Resources/Localization/en-US.json` (validaci hlídá `ToolingTests`)
- Push: `git -c credential.helper= -c credential.helper='!gh auth git-credential' push`

## Pravidla
- Pravidla kódu, závislostí, lokalizace, HIG a výkonu jsou v `CONTRIBUTING.md`, bezpečnost v `SECURITY.md`. Zde jen to, co z nich přímo nevyplývá:
- Žádná nová závislost bez souhlasu. Povolené: `minor-swift-core`, SwiftTerm (pinnutý přesně). Stuby PHP přes Reflection z vybraného PHP.
- Neznámý projekt = Omezený režim (žádné nástroje, Git, gopls, Composer, Docker, debugger z projektu); hesla jen v Klíčence, nikdy v argumentech, prostředí ani logu.
- Když se rozhodnutí z README („Design decisions“) ukáže jako špatné, zastav a popiš varianty; technologii neměň sám.
- Kód, komentáře a dokumentace anglicky; tento soubor a odpovědi česky. Žádná zmínka o konkurenčních IDE.
- Implementuj sám, bez delegace na Sonnet subagenta.
- GUI: aplikace spuštěná z mého shellu nedostává vstup; ruční test nech na uživateli (spuštění z Finderu). `--snapshot` nevidí chyby vrstev, ověřuj složené okno.
- Dokumentaci neprodukuj navíc: README/CONTRIBUTING/SECURITY/CHANGELOG, postup vydání jen v README.

## Workflow
Po dokončeném bloku aktualizuj „Pracovní pozici“ níže, commitni a řekni uživateli, že může vyčistit kontext. Na „pokračuj“ čti pozici a jeď podle „Next step“.

## Pracovní pozice (aktualizováno 2026-11-30)
- Spouštění (větev `run-and-tests`): menu Run, `ProjectRun` + `RunActions`, karty v terminálu; soubor, testy (go test, PHPUnit, Nette Tester) celé i po souboru, Composer. Jen důvěryhodný projekt, před spuštěním uloží upravené soubory (bez formátování). Go testy jen s `go.mod` v kořeni. Nezkoušeno v GUI.
- Výsledky testů (větev `test-results`): sekce Tests v dolním panelu, `TestReport` (JUnit z PHPUnit a Testeru, text `go test` zkopírovaný přes `tee`) + `TestsPanel`; jen selhání se skokem na řádek; po prvním selhání běhu se panel sám otevře. Parser ověřen na skutečných reportech, v GUI nezkoušeno.
- Hotovo: migrace na Minor základ (merged), PHP tokenizer (`novami/minor-ide#2`, merged), ruleset na `main`, PHP parser kompletní (`novami/minor-ide#3`, merged): deklarace, příkazy, výrazy (vč. closures, anonymních tříd, match), interpolace/heredoc, obnova po chybách, ploché pole uzlů. PHP index, základ (`novami/minor-ide#4`): sběr deklarací (`PHPSymbolCollector`, rozlišení jmen tříd přes namespace/use) a vyhledávání podle FQN (`PHPIndex`), plnění na pozadí (`PHPIndexer`: soubory projektu mimo `.gitignore` + Composer autoload přes `PHPAutoload`, sleduje změny), startuje při otevření PHP souboru. Stuby PHP (`PHPStubs` + `PHPStubScript`): Reflection PHP z PATH, jen v důvěryhodném projektu, cache v `~/Library/Caches`. Skok na definici (`novami/minor-ide#5`): `PHPDefinition` (jména přes `PHPNameScope`, členy jen u staticky známé třídy), napojeno na ⌘B a ⌘+klik; Hover a F1 (`novami/minor-ide#6`): `PHPHover`, signatura a doc komentář. Completion (stejná větev): `PHPCompletion`, členy staticky známých tříd, proměnné, jména s doplněním `use`; bez kvalifikovaných jmen. Typy (`novami/minor-ide#7`): `PHPType` + PHPDoc, `PHPInference` (přiřazení, parametry, foreach, catch, `use`; bez sledování toku a `instanceof`). Find Usages (`novami/minor-ide#8`): `PHPUsages`, lokální proměnné a deklarace v souborech projektu přes `PHPDefinition`; nehledá v řetězcích a komentářích, přepsané metody potomků, `new` u `__construct`, proměnné povýšeného parametru. Rename (větev `php-rename`): `PHPRename` + náhled v `RenameSheet`; členy včetně hierarchie, soubor třídy se přejmenuje s ní, nejistá místa se jen ohlásí; nemění doc komentáře, řetězce, pojmenované argumenty ani `use T { m as x; }`. Syntaktické chyby PHP (větev `php-diagnostics`): `SyntaxCheck.swift` kontroluje otevřené PHP dokumenty parserem (i v Omezeném režimu), podtržení + panel Problems. Nic z toho nebylo ručně zkoušené v GUI.
- PHP diagnostika z indexu (větev `php-inspections`): `PHPInspection`, nepoužité `use` a neznámé třídy a funkce (jen se stuby, tedy v důvěryhodném projektu; konstanty ne, `define()` se neindexuje); rozšíření nenačtená v PHP z PATH se hlásí jako neznámá. Nezkoušeno v GUI.
- Revize aplikace (větev `review-fixes`): terminál bez schránky a cizích odkazů, ochrana před ztrátou dat při nahrazování a aktualizaci, `Glob`, `ToolProcess`, `DirectoryReader`, ladicí kód jen v Debug, `SECURITY.md` popisuje skutečný stav. Rozhodnuto: formuláře DB a serverů zůstávají, nástroje dostávají prostředí aplikace.
- SwiftTerm 1.99.4 (řada 2.0); s novou verzí zkontrolovat jeho build plugin, upravit `.github/trusted-package-plugins.json` a `TerminalDelegateGuard` (nové metody delegáta). Terminál nezkoušen v GUI.
- PHPStan (větev `php-phpstan`): `PHPStan` + `PHPStanAnalysis`, jen důvěryhodný projekt s `phpstan.neon(.dist)`/`phpstan.dist.neon`, binárka z `vendor/bin`, jinak z PATH; po uložení daný soubor (i mimo `paths` z konfigurace), celý projekt přes Navigate; nálezy v editoru a Problems, vestavěná hlášení neznámých jmen se neopakují. Stav a selhání ukazuje jen panel Problems. Nezkoušeno v GUI ani se skutečným PHPStanem.
- Toolchainy (větev `toolchains`): `Toolchains` najde instalace PHP a Go, File › Toolchains… je vybírá per projekt (`.minoride/local.json`, jen důvěryhodný projekt, bere se jen nalezená instalace); platí pro stuby, PHPStan a gopls, ne pro terminál. Nezkoušeno v GUI.
- Zdroj PHP (rozhodnuto): aplikace nic nestahuje, jen nabízí `brew install php` (Settings › Tools a Toolchains bez nalezeného PHP).
- Úklid LSP klienta (větev `lsp-cleanup`): klient je jen pro gopls (`JSONRPCClient` v `Core/LSP`), ruční Restart se nepočítá jako pád, `window/showMessage` se neloguje dvakrát. Nezkoušeno v GUI.
- Git, změny a commit (větev `git-changes`): `GitStatus` + operace v `GitChanges.swift`, sekce Git v dolním panelu (⌘K, `GitPanel`): celé soubory do commitu, porovnání s HEAD, commit/amend s hooky, zahození jen přes Koš. Jen důvěryhodný projekt. Nezkoušeno v GUI.
- Git, větve a vzdálené repozitáře (větev `git-sync`): přepnutí a založení větve, fetch, pull (jen fast-forward), push (nikdy force, nová větev se zveřejní); tlačítka v sekci Git a menu Git. Hesla jen z SSH agenta nebo credential helperu. Chybí mazání větví, merge/rebase, historie, blame a zahrnutí po částech souboru. Nezkoušeno v GUI.
- Next: Docker (README roadmap), nejdřív návrh rozsahu. Nová práce na větvi z `main`; hotovou větev pushnout, otevřít PR a po zeleném CI mergnout bez ptaní.
- Otevřené: neověřen podepsaný release, notarizace, updater a ruční test z Finderu; Help book bez vyhledávacích indexů; chybí XCTest benchmark editoru; chybí secrets pro release; nerozhodnuto: formátování PHP, String Catalogs místo vlastní lokalizace.
- Prostředí: Xcode 26 s Metal Toolchain (`xcodebuild -downloadComponent MetalToolchain`).
