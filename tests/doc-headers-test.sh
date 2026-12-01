#!/bin/sh
# Tests for scripts/check-doc-headers.sh, in a throwaway git repository under out/ (the real repo is not touched).
# About 6 container runs.
#  1. A tracked doc's body is edited and its header is not (the bug of 2026-12-01): exit 1, the file is named.
#  2. The same edit with the header changed too: exit 0.
#  3. An untracked doc (README.md) edited the same way: exit 0.
#  4. An uncommitted body edit counts too.
#  5. No base commit: exit 2, and the message says nothing was checked.
#  6. A header-only edit: exit 0.
#  7. Same-day edit of a doc with a Version row: body edit alone exits 1 (file named); the same edit with only the
#     Version row bumped (Date untouched) exits 0. This is the convention for specs/*.md and docs/ENVIRONMENT.md.
set -u
cd "$(dirname "$0")/.."
SCRIPT=$PWD/scripts/check-doc-headers.sh
fail=0
check() { if [ "$1" = ok ]; then echo "PASS: $2"; else echo "FAIL: $2"; fail=1; fi; }
mkdir -p out
R=$PWD/out/.doc-headers-test-repo
LOG=$PWD/out/.doc-headers-test.log
trap 'rm -rf "$R" "$LOG"' EXIT
rm -rf "$R"; mkdir -p "$R/docs" "$R/specs"
g() { git -C "$R" -c user.name=t -c user.email=t@example.invalid "$@"; }
g init -q -b main
printf '# Plan\n\n| | |\n|---|---|\n| Version | 0.1 |\n| Date | 2026-11-01 |\n\nbody one\nbody two\n' > "$R/docs/PLAN.md"
printf '# Spec\n\n| | |\n|---|---|\n| Version | v1 |\n| Date | 2026-12-01 |\n\nspec body\n' > "$R/specs/s.md"
printf '# Read me\n\nbody\n' > "$R/README.md"
g add -A; g commit -q -m base
g checkout -q -b work
run() { REPO_DIR=$R BASE=main "$SCRIPT" >"$LOG" 2>&1; }

sed 's/body one/body ONE/' "$R/docs/PLAN.md" > "$R/p" && mv "$R/p" "$R/docs/PLAN.md"
run; rc=$?
[ "$rc" -eq 1 ] && check ok "a body edit with no header change exits 1 (uncommitted)" || check bad "body edit exits 1 (got $rc)"
grep -q "docs/PLAN.md" "$LOG" && check ok "the file is named" || check bad "the file is named"
g commit -qam "body only"
run; rc=$?
[ "$rc" -eq 1 ] && check ok "still exits 1 once committed" || check bad "still exits 1 once committed (got $rc)"

sed 's/| Version | 0.1 |/| Version | 0.2 |/' "$R/docs/PLAN.md" > "$R/p" && mv "$R/p" "$R/docs/PLAN.md"
run; rc=$?
[ "$rc" -eq 0 ] && check ok "the same edit with a version bump exits 0" || check bad "version bump exits 0 (got $rc)"

g commit -qam "bump"
printf 'more\n' >> "$R/README.md"; g commit -qam "readme"
run; rc=$?
[ "$rc" -eq 0 ] && check ok "README.md is not checked" || check bad "README.md is not checked (got $rc)"

BASE=no-such-branch REPO_DIR=$R "$SCRIPT" >"$LOG" 2>&1; rc=$?
[ "$rc" -eq 2 ] && grep -q "Nothing was checked" "$LOG" && check ok "a missing base exits 2" || check bad "a missing base exits 2 (got $rc)"

g checkout -q main; g checkout -q -b work2
sed 's/| Date | 2026-11-01 |/| Date | 2026-12-01 |/' "$R/docs/PLAN.md" > "$R/p" && mv "$R/p" "$R/docs/PLAN.md"
run; rc=$?
[ "$rc" -eq 0 ] && check ok "a header-only edit exits 0" || check bad "a header-only edit exits 0 (got $rc)"

g checkout -q main; g checkout -q -b work3
sed 's/spec body/spec body, corrected/' "$R/specs/s.md" > "$R/p" && mv "$R/p" "$R/specs/s.md"
run; rc=$?
[ "$rc" -eq 1 ] && grep -q "specs/s.md" "$LOG" && check ok "same-day body edit, Version and Date untouched: exits 1, file named" || check bad "same-day body edit exits 1 (got $rc)"
sed 's/| Version | v1 |/| Version | v2 |/' "$R/specs/s.md" > "$R/p" && mv "$R/p" "$R/specs/s.md"
grep -q '| Date | 2026-12-01 |' "$R/specs/s.md" && check ok "the Date row is still untouched" || check bad "the Date row is still untouched"
run; rc=$?
[ "$rc" -eq 0 ] && check ok "same-day body edit with only the Version row bumped exits 0" || check bad "Version-only bump exits 0 (got $rc)"

exit "$fail"
