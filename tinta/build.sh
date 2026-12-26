#!/bin/sh
# SPDX-License-Identifier: AGPL-3.0-or-later
# build.sh [OUT] : gets the Tinta version these changes were written for, applies them, and leaves the
# finished plugin in OUT/tinta.koplugin (default: build/ next to this file). Needs git and python3.
set -e
REPO=https://github.com/henriquefps/tinta-koreader
COMMIT=9c70aa08132ccb7a12d4eb1bf639809fa8740d74
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:-$HERE/build}
if [ -e "$OUT/tinta.koplugin" ]; then
    echo "$OUT/tinta.koplugin is already there, move it away first" >&2
    exit 1
fi
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
SRC=$(mktemp -d)
trap 'rm -rf "$SRC"' EXIT
# Unix line endings, also when this runs on Windows
git init -q "$SRC"
git -C "$SRC" config core.autocrlf false
git -C "$SRC" fetch -q --depth 1 "$REPO" "$COMMIT"
git -C "$SRC" checkout -q FETCH_HEAD
git -C "$SRC" apply "$HERE/font-scale.patch"
"${PYTHON:-python3}" "$HERE/restyle.py" "$SRC/tinta.koplugin"
"${PYTHON:-python3}" "$HERE/sleepfix.py" "$SRC/tinta.koplugin"
cp "$SRC/LICENSE" "$SRC/tinta.koplugin/LICENSE"
mv "$SRC/tinta.koplugin" "$OUT/"
echo "Built $OUT/tinta.koplugin"
