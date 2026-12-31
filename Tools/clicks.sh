#!/bin/bash
# Usage: Tools/clicks.sh <Debug MinorIDE.app> [scene…]   uses the app with the mouse and keys and prints what failed
# Build it with a bundle identifier of its own, so it does not touch the settings of the installed app:
#   xcodebuild -scheme MinorIDE build CODE_SIGN_IDENTITY=- APP_BUNDLE_IDENTIFIER=test.clicks.ide
# The projects and pictures stay in $CLICKS_DIR, a new temporary folder by default.
set -e
app=$1; shift
scenes=${*:-tabs tree git conflict stash editor database}
dir=${CLICKS_DIR:-$(mktemp -d)}
id=$(defaults read "$(cd "$app" && pwd)/Contents/Info" CFBundleIdentifier)
case $id in test.*) defaults delete "$id" > /dev/null 2>&1 || true ;; *) echo "The app needs an identifier that starts with test., this one is $id"; exit 1 ;; esac
mkdir -p "$dir"

project() {
	local p=$1/project
	mkdir -p "$p/src"
	for name in a b c d; do printf 'one\ntwo\nthree\n' > "$p/$name.txt"; done
	printf '<?php\n\nfinal class Deep\n{\n}\n' > "$p/src/Deep.php"
	git -C "$p" init -q -b main
	git -C "$p" config user.name Clicks
	git -C "$p" config user.email clicks@example.com
	git -C "$p" config commit.gpgsign false
	git -C "$p" add .
	git -C "$p" commit -qm "First"
}

change() { for name in a b; do printf 'one\n%s\nthree\n' "$2" > "$1/project/$name.txt"; done; }

for scene in $scenes; do
	rm -rf "${dir:?}/$scene"
	mkdir -p "$dir/$scene/home"
	project "$dir/$scene"
	case $scene in
	git | stash) change "$dir/$scene" changed ;;
	conflict)
		git -C "$dir/$scene/project" switch -qc other
		change "$dir/$scene" theirs
		git -C "$dir/$scene/project" commit -qam "Theirs"
		git -C "$dir/$scene/project" switch -q main
		change "$dir/$scene" ours
		git -C "$dir/$scene/project" commit -qam "Ours"
		git -C "$dir/$scene/project" merge -q other > /dev/null 2>&1 || true
		;;
	editor)
		printf '<?php\n\nfinal class Hero\n{\n\tpublic function name(): string\n\t{\n\t\treturn "x";\n\t}\n}\n' > "$dir/$scene/project/src/Hero.php"
		printf '<?php\n\nfunction run(): string\n{\n\t$hero = new Hero();\n\treturn $hero->name();\n}\n' > "$dir/$scene/project/src/Use.php"
		;;
	database)
		p=$dir/$scene/project
		mkdir -p "$p/db" "$p/.minoride"
		echo "CREATE TABLE users (id INTEGER PRIMARY KEY, name VARCHAR(20) NOT NULL, mail TEXT);" > "$p/db/001_users.sql"
		printf 'CREATE TABLE orders (\n\tid INTEGER PRIMARY KEY,\n\ttotal INTEGER NOT NULL\n);\n' > "$p/db/002_orders.sql"
		sqlite3 "$p/data.sqlite" "CREATE TABLE users (id INTEGER PRIMARY KEY, name VARCHAR(20) NOT NULL, mail TEXT, note TEXT);
			CREATE TABLE orders (id INTEGER PRIMARY KEY, total TEXT NOT NULL);
			INSERT INTO users (id, name, mail) VALUES (1, 'Adam', 'a@example.com'), (2, 'Dana', 'd@example.com');"
		printf '{"databases": [{"id": "11111111-2222-3333-4444-555555555555", "kind": "sqlite", "name": "Shop", "file": "%s", "host": "", "database": "", "user": "", "production": false}]}' "$p/data.sqlite" > "$p/.minoride/local.json"
		;;
	esac
	# None takes this long, one that hangs is stopped.
	MINORIDE_CLICKS=$scene CFFIXED_USER_HOME="$dir/$scene/home" perl -e 'alarm 100; exec @ARGV' "$app/Contents/MacOS/MinorIDE" \
		--snapshot "$dir/$scene/$scene.png" "$dir/$scene/project" > "$dir/$scene/log.txt" 2>&1 &
done
wait
for scene in $scenes; do
	grep -E "^FAIL|^clicks:" "$dir/$scene/log.txt" || echo "clicks: $scene did not finish, see $dir/$scene/log.txt"
done
echo "$dir"
