#!/bin/sh
# Usage: Tools/l10n.sh generate | validate --require cs-CZ --require de-DE --require es-419 --require fr-FR --require ja-JP --require pl-PL   (run from the repository root)
set -e
exec swift run -q --package-path Tools/L10n l10n "$@"
