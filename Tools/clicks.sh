#!/bin/bash
# Usage: Tools/clicks.sh <Debug MinorIDE.app> [scene…]   uses the app with the mouse and keys and prints what failed
# Build it with a bundle identifier of its own, so it does not touch the settings of the installed app:
#   xcodebuild -scheme MinorIDE build CODE_SIGN_IDENTITY=- APP_BUNDLE_IDENTIFIER=test.clicks.ide
# The scene php needs CLICKS_PHP, a PHP, and CLICKS_XDEBUG, the xdebug.so built for it, and is left out without them.
# The projects and pictures stay in $CLICKS_DIR, a new temporary folder by default.
set -e
app=$1; shift
scenes=${*:-tabs tree git conflict stash editor database debug tests settings templates latte ${CLICKS_XDEBUG:+php}}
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
	debug)
		printf 'function add(a, b) {\n\tconst sum = a + b;\n\treturn sum;\n}\nconst hero = { name: "Adam", level: 3 };\nlet total = 0;\nfor (let i = 1; i <= 6; i++) {\n\ttotal = add(total, i);\n\tconsole.log("total " + total + hero.name);\n}\nconsole.log("waiting");\nsetInterval(() => { total += 1; }, 20);\n' > "$dir/$scene/project/main.js"
		printf 'throw new Error("wrong");\n' > "$dir/$scene/project/bad.js"
		;;
	php)
		p=$dir/$scene/project
		printf '<?php\nfinal class Hero\n{\n\tpublic string $name = "Adam";\n\tpublic int $level = 3;\n}\n\nfunction add(int $a, int $b): int\n{\n\t$sum = $a + $b;\n\treturn $sum;\n}\n\n$hero = new Hero();\n$total = 0;\nfor ($i = 1; $i <= 6; $i++) {\n\t$total = add($total, $i);\n\techo "total $total ";\n}\ntry {\n\tthrow new LogicException("caught");\n} catch (LogicException) {\n\techo "handled\\n";\n}\necho "end\\n";\n' > "$p/main.php"
		printf '<?php\nthrow new LogicException("wrong");\n' > "$p/bad.php"
		# The app asks the login shell for the PATH: this PHP comes first there, and php.ini stays as it is.
		mkdir -p "$dir/$scene/bin"
		printf '#!/bin/sh\nexec "%s" "-dzend_extension=%s" "$@"\n' "$CLICKS_PHP" "$CLICKS_XDEBUG" > "$dir/$scene/bin/php"
		chmod +x "$dir/$scene/bin/php"
		printf 'export PATH="%s:$PATH"\n' "$dir/$scene/bin" > "$dir/$scene/bin/.zshrc"
		;;
	settings | templates)
		printf '<?php\n\nfunction run( $a ){\n\treturn $a;\n}\n' > "$dir/$scene/project/src/Run.php"
		;;
	latte)
		p=$dir/$scene/project
		mkdir -p "$p/vendor/nette" "$p/app/presenters" "$p/app/templates/Home"
		printf '<?php\nnamespace Nette\\Application\\UI;\n\nclass Form\n{\n\tpublic function addText(string $name): self\n\t{\n\t\treturn $this;\n\t}\n}\n\nabstract class Presenter\n{\n\tpublic $template;\n}\n' > "$p/vendor/nette/nette.php"
		printf '<?php\nnamespace App;\n\nfinal class Hero\n{\n\tpublic string $nick = "x";\n}\n' > "$p/app/Hero.php"
		cat > "$p/app/presenters/HomePresenter.php" <<-'PHP'
			<?php
			namespace App;

			use Nette\Application\UI\Form;

			final class HomePresenter extends \Nette\Application\UI\Presenter
			{
				public function renderDefault(): void
				{
					$this->template->headline = "Hello";
					$this->template->hero = new Hero();
				}

				public function renderDetail(int $id): void
				{
					$this->template->id = $id;
				}

				protected function createComponentContact(): Form
				{
					$form = new Form();
					$form->addText("mail");
					return $form;
				}
			}
		PHP
		printf '<title>{block title}Shop{/block}</title>\n{include content}\n' > "$p/app/templates/@layout.latte"
		printf '{block content}\n<h1>{$headline}</h1>\n<a n:href="detail, 5">More</a>\n{include "part.latte"}\n{form contact}\n\t{input mail}\n{/form}\n<p></p>\n{/block}\n' > "$p/app/templates/Home/default.latte"
		printf '{block content}\n<a n:href="default">{$id}</a>\n{/block}\n' > "$p/app/templates/Home/detail.latte"
		printf '<i>part</i>\n' > "$p/app/templates/Home/part.latte"
		;;
	tests)
		p=$dir/$scene/project
		printf 'module example.com/calc\n\ngo 1.21\n' > "$p/go.mod"
		printf 'package calc\n\nfunc Add(a, b int) int {\n\treturn a + b\n}\n\nfunc Sub(a, b int) int {\n\tif a > 100 {\n\t\treturn 0\n\t}\n\treturn a + b // wrong\n}\n' > "$p/calc.go"
		printf 'package calc\n\nimport "testing"\n\nfunc TestAdd(t *testing.T) {\n\tif Add(1, 2) != 3 {\n\t\tt.Fatal("add")\n\t}\n}\n\nfunc TestSub(t *testing.T) {\n\tif got := Sub(5, 2); got != 3 {\n\t\tt.Fatalf("got %%d", got)\n\t}\n}\n' > "$p/calc_test.go"
		;;
	esac
	shell=()
	[ "$scene" = php ] && shell=(SHELL=/bin/zsh "ZDOTDIR=$dir/php/bin" "MINORIDE_CLICKS_PHP=$dir/php/bin/php")
	# None takes this long, one that hangs is stopped.
	env "${shell[@]}" MINORIDE_CLICKS=$scene CFFIXED_USER_HOME="$dir/$scene/home" perl -e 'alarm 100; exec @ARGV' "$app/Contents/MacOS/MinorIDE" \
		--snapshot "$dir/$scene/$scene.png" "$dir/$scene/project" > "$dir/$scene/log.txt" 2>&1 &
done
wait
for scene in $scenes; do
	grep -E "^FAIL|^clicks:" "$dir/$scene/log.txt" || echo "clicks: $scene did not finish, see $dir/$scene/log.txt"
done
echo "$dir"
