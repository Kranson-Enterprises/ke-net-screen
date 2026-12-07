#!/bin/bash
# syntax-check.sh — syntax-check every tracked script, then lint the shell scripts.
#
# Usage: scripts/syntax-check.sh [--require-shellcheck]
#
# The scripts come from `git ls-files` (submodule contents are not listed): shell scripts by
# a .sh name or a sh/bash shebang, Python by a .py name or a python shebang, so a new script
# is checked without being added to a list. What each check tells you when it fails:
#   1. bash -n / sh -n   a shell syntax error: that script would not run at all.
#   2. ast.parse         a Python syntax error: that script would not run at all.
#   3. shellcheck -S error  a construct shellcheck is sure is a bug. Warnings and style
#                        findings are not checked here. Without shellcheck installed this
#                        step prints a note and is skipped; --require-shellcheck (CI)
#                        makes a missing shellcheck a failure instead.
# Exit 0 when every check passes, 1 otherwise. scripts/pre-release-check.sh and the Gitea
# validate job both run it.
set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1
REQUIRE_SC=0
case ${1:-} in
    '') ;;
    --require-shellcheck) REQUIRE_SC=1 ;;
    *) echo "usage: scripts/syntax-check.sh [--require-shellcheck]" >&2; exit 2 ;;
esac

bash_files=() sh_files=() py_files=()
while IFS= read -r -d '' f; do
    [[ -f $f && ! -L $f ]] || continue          # submodule entries and links
    kind=
    case $f in *.sh) kind=bash ;; *.py) kind=py ;; esac
    IFS= read -r first < "$f" || true
    case $first in
        '#!'*python*)                       kind=py ;;
        '#!/bin/sh'|'#!/bin/sh '*|'#!/usr/bin/env sh'*) kind=sh ;;
        '#!'*bash*)                         kind=bash ;;
    esac
    case $kind in
        bash) bash_files+=("$f") ;;
        sh)   sh_files+=("$f") ;;
        py)   py_files+=("$f") ;;
    esac
done < <(git ls-files -z)

rc=0
echo "[check] shell syntax: ${#bash_files[@]} bash scripts (bash -n), ${#sh_files[@]} sh scripts (sh -n)"
for f in "${bash_files[@]}"; do bash -n "$f" || { echo "[fail] syntax error: $f"; rc=1; }; done
for f in "${sh_files[@]}";   do sh -n "$f"   || { echo "[fail] syntax error: $f"; rc=1; }; done

echo "[check] python syntax: ${#py_files[@]} files (ast.parse)"
python3 - "${py_files[@]}" <<'EOPY' || rc=1
import ast, sys
bad = 0
for f in sys.argv[1:]:
    try:
        ast.parse(open(f, encoding="utf-8").read(), f)
    except SyntaxError as e:
        print(f"[fail] syntax error: {f}: {e}")
        bad = 1
sys.exit(bad)
EOPY

if command -v shellcheck >/dev/null 2>&1; then
    echo "[check] shellcheck -S error ($(shellcheck --version | sed -n 's/^version: //p')): $(( ${#bash_files[@]} + ${#sh_files[@]} )) shell scripts"
    shellcheck -S error -x "${bash_files[@]}" "${sh_files[@]}" || { echo "[fail] shellcheck found errors (above)"; rc=1; }
elif (( REQUIRE_SC )); then
    echo "[fail] shellcheck is not installed (--require-shellcheck)"; rc=1
else
    echo "[skip] shellcheck is not installed; install it (apt install shellcheck) to lint at -S error"
fi
exit "$rc"
