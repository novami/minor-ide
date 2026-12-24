# MinorIDE

Nativní IDE pro PHP a Go na macOS (Apple Silicon), celé ve Swiftu. Popis, architektura a rozhodnutí: `README.md`; pravidla pro přispěvatele: `CONTRIBUTING.md`; bezpečnostní model: `SECURITY.md`. Další dokumenty neexistují (historie je v gitu).

## Příkazy
- Test: `xcodebuild test -scheme MinorIDE -destination 'platform=macOS,arch=arm64' -parallel-testing-enabled YES -parallel-testing-worker-count 4`; `swiftlint lint --strict` musí být čistý (CI vynucuje)
- Build: `xcodebuild -scheme MinorIDE -destination 'platform=macOS,arch=arm64' build`; Release s `CODE_SIGNING_ALLOWED=NO`
- `Tools/l10n.sh generate` po změně `Resources/Localization/en-US.json` (validaci hlídá `ToolingTests`)
- Push: `git -c credential.helper= -c credential.helper='!gh auth git-credential' push`

## Pravidla
- Pravidla kódu, závislostí, lokalizace, HIG a výkonu jsou v `CONTRIBUTING.md`, bezpečnost v `SECURITY.md`. Zde jen to, co z nich přímo nevyplývá:
- Žádná nová závislost bez souhlasu. Povolené: jen `minor-swift-core`. Stuby PHP přes Reflection z vybraného PHP.
- Neznámý projekt = Omezený režim (žádné nástroje, Git, gopls, Composer, Docker, debugger z projektu); hesla jen v Klíčence, nikdy v argumentech, prostředí ani logu.
- Když se rozhodnutí z README („Design decisions“) ukáže jako špatné, zastav a popiš varianty; technologii neměň sám.
- Kód, komentáře a dokumentace anglicky; odpovědi česky.
