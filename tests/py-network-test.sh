#!/bin/sh
# Tests the py() function of scripts/deploy.sh and scripts/verify.sh: a network belongs to one call only.
# The regression: the network came from a variable set in front of the function call (PYNET=x py ...). POSIX leaves it
# open whether that stays set after a function returns, and in bash's posix mode (/bin/sh on macOS) it does. The next
# py call then asked for a network that had been removed. Each script's own py() is cut out of the file and called
# twice in one shell, with a fake docker that only records its arguments. No container, no network. Instant.
set -u
cd "$(dirname "$0")/.."
fail=0
check() { if [ "$1" = ok ]; then echo "PASS: $2"; else echo "FAIL: $2"; fail=1; fi; }
t()    { d=$1; shift; if "$@"; then check ok "$d"; else check bad "$d"; fi; }
not()  { ! "$@"; }
T=$(mktemp -d "${TMPDIR:-/tmp}/gr-py-test.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
call() { sed -n "$1p" "$T/calls.log" | grep -q -e "$2"; }   # line number, pattern

for s in scripts/deploy.sh scripts/verify.sh; do
  sed -n '/^py() {/,/^}/p' "$s" > "$T/py.sh"
  t "$s: py() is found" [ -s "$T/py.sh" ]
  : > "$T/calls.log"
  /bin/sh -c '
    set -u
    docker() { echo "docker $*" >> "$T/calls.log"; }
    LABEL=l D=out/x PY_IMAGE=img T=$1
    . "$T/py.sh"
    py --net gr-some-net first.module --flag one
    py second.module --flag two
  ' sh "$T"
  t "$s: two calls, two containers" [ "$(wc -l < "$T/calls.log")" -eq 2 ]
  t "$s: the call with --net is put on that network" call 1 '--network gr-some-net'
  t "$s: --net itself is not passed to the module" call 1 'python -m first.module --flag one$'
  t "$s: the next call has no --network at all" not call 2 '--network'
  t "$s: the next call runs its module" call 2 'python -m second.module --flag two$'
  t "$s: no shared network variable is left" not grep -q '\${PYNET\|PYNET=[^ ]* *py ' "$s"
done
t "scripts/deploy.sh also clears an inherited PYNET" grep -q '^ *EXPLOIT_NETWORK .*PYNET\|^unset .*PYNET' scripts/deploy.sh
exit $fail
