#!/bin/sh
# Tests for scripts/deploy.sh and the two Makefile targets (M2-10). Nothing real runs: the script is copied into a
# temporary folder where docker, git, make and the step scripts are fakes that only record how they were called.
# No container, no network, no GitHub. A few seconds. The close decision itself is tested in
# tests/test_deploy_confirm.py; here the checks are the flags, the refusal, and the order of what the script calls.
set -u
cd "$(dirname "$0")/.."
ROOT=$PWD
fail=0
check() { if [ "$1" = ok ]; then echo "PASS: $2"; else echo "FAIL: $2"; fail=1; fi; }
T=$(mktemp -d "${TMPDIR:-/tmp}/gr-deploy-test.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT
REAL_MAKE=$(command -v make)

mkdir -p "$T/repo/scripts" "$T/repo/scan" "$T/bin"
cp scripts/deploy.sh scripts/isolation.sh "$T/repo/scripts/"
cp scan/semgrep.conf scan/python.conf "$T/repo/scan/"
cp Makefile "$T/repo/"
LOG=$T/calls.log; export LOG T

# ---- the fakes. FAKE_FAIL names the one call that fails. ----
cat > "$T/bin/docker" <<'EOF'
#!/bin/sh
echo "docker $*" >> "$LOG"
case "$*" in
  info) [ "${FAKE_FAIL:-}" = docker ] && exit 1 ;;
  *"confirm preflight"*) echo "token=${GITHUB_TOKEN:+set}" >> "$LOG"; [ "${FAKE_FAIL:-}" = preflight ] && exit 1 ;;
  *"confirm check"*"--stage dry"*) [ "${FAKE_FAIL:-}" = check-dry ] && exit 1 ;;
  *"confirm check"*"--stage live"*) [ "${FAKE_FAIL:-}" = check-live ] && exit 1 ;;
  *"confirm close"*) [ "${FAKE_FAIL:-}" = close ] && exit 3 ;;
  *login_check*) [ "${FAKE_FAIL:-}" = login ] && exit 2 ;;
  "image inspect"*) echo "sha256:fake" ;;
  "tag "*) [ "${FAKE_FAIL:-}" = tag ] && exit 1 ;;
  "container inspect"*) [ "${FAKE_FAIL:-}" = no-live ] && exit 1; echo "id1 start1" ;;
  "inspect -f {{.Image}} gr-juice-shop") echo "sha256:fake" ;;
  "rm -f -v gr-juice-shop"|"rm gr-juice-shop") [ "${FAKE_FAIL:-}" = remove ] && exit 1 ;;
  "stop gr-juice-shop") [ "${FAKE_FAIL:-}" = stop ] && exit 1 ;;
esac
exit 0
EOF
cat > "$T/bin/git" <<'EOF'
#!/bin/sh
echo "git $*" >> "$LOG"
case "$1" in
  remote) echo "git@github.com:o/r.git" ;;
  fetch) [ "${FAKE_FAIL:-}" = fetch ] && exit 1 ;;
  rev-parse) echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ;;
  archive) mkdir -p "$T/empty/app"; tar -C "$T/empty" -cf - app ;;
esac
exit 0
EOF
cat > "$T/bin/make" <<'EOF'
#!/bin/sh
echo "make $*" >> "$LOG"
[ "${FAKE_FAIL:-}" = build ] && exit 2
exit 0
EOF
cat > "$T/repo/scripts/scan.sh" <<'EOF'
#!/bin/sh
echo "scan app=${SCAN_APP:-} out=${SCAN_OUTPUT_FILE:-} noexpect=${SCAN_NO_EXPECT:-} rules=${SCAN_RULESETS:-default}" >> "$LOG"
exit 0
EOF
cat > "$T/repo/scripts/exploit.sh" <<'EOF'
#!/bin/sh
echo "exploit net=${EXPLOIT_NETWORK:-default} app=${EXPLOIT_APP:-default} $*" >> "$LOG"
exit 1
EOF
cat > "$T/repo/scripts/up.sh" <<'EOF'
#!/bin/sh
echo "up timeout=${UP_TIMEOUT:-default} version=${UP_EXPECT_VERSION:-default}" >> "$LOG"
[ "${FAKE_FAIL:-}" = up ] && exit 1
exit 0
EOF
chmod +x "$T"/bin/* "$T"/repo/scripts/*.sh

run() {  # FAKE_FAIL value, then the script's arguments. Sets rc. Output goes to $T/out.log.
  _f=$1; shift
  : > "$LOG"
  (cd "$T/repo" && PATH="$T/bin:$PATH" FAKE_FAIL=$_f GITHUB_TOKEN=${TOKEN-made-up-token} scripts/deploy.sh "$@") > "$T/out.log" 2>&1
  rc=$?
}
called()  { grep -q -e "$1" "$LOG"; }
line()    { grep -n -e "$1" "$LOG" | head -n 1 | cut -d: -f1; }
before()  { a=$(line "$1"); b=$(line "$2"); [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; }
t()       { d=$1; shift; if "$@"; then check ok "$d"; else check bad "$d"; fi; }
not()     { ! "$@"; }
says()    { grep -q -e "$1" "$T/out.log"; }
LIVE='^docker tag \|^docker stop \|^docker rm .*gr-juice-shop\|^up '
CLOSE='confirm close'

# ---- refusal ----
run "" ; t "no flag exits 2" [ $rc -eq 2 ]
t "no flag calls nothing at all (no docker, no git, no build)" [ ! -s "$LOG" ]
t "the refusal prints the exact command to confirm" says 'make deploy CONFIRM_SWAP=yes'
t "the refusal says what would happen to the live container" says 'stop and remove.*gr-juice-shop'
t "the refusal says there is no rollback" says 'no rollback'
t "the refusal points at the dry run" says 'make deploy-dry-run'
for bad in --confirm --confirm-swap=yes yes --force; do
  run "" "$bad"; t "'$bad' is refused with nothing called" [ $rc -eq 2 -a ! -s "$LOG" ]
done
run "" --dry-run --confirm-swap; t "two flags are refused with nothing called" [ $rc -eq 2 -a ! -s "$LOG" ]
: > "$LOG"; (cd "$T/repo" && PATH="$T/bin:$PATH" CONFIRM_SWAP=yes scripts/deploy.sh) >/dev/null 2>&1; rc=$?
t "an environment variable does not confirm" [ $rc -eq 2 -a ! -s "$LOG" ]

# ---- dry run ----
TOKEN= run "" --dry-run; t "dry run passes and exits 0, with no token" [ $rc -eq 0 ]
unset TOKEN   # a variable set in front of a function call can stay set in sh
t "dry run builds a candidate image from the export of main" called '^make .*build-app JS_IMAGE=governed-remediation/juice-shop:deploy-candidate APP_DIR=out/deploy/main/app'
t "dry run exports origin/main, not the working tree" called '^git archive aaaa'
t "dry run scans the export" called '^scan app=out/deploy/main/app out=dry-semgrep.sarif noexpect=1'
t "dry run attacks the throwaway, never the live app" called '^exploit net=gr-deploy-net app=gr-deploy-app --out out/deploy/dry-exploit.json'
t "the throwaway network is internal and labelled" called '^docker network create --internal --label project=governed-remediation gr-deploy-net'
t "the throwaway publishes no port" not called '^docker run .* -p \|--publish'
t "the throwaway carries the label" called '^docker run -d --name gr-deploy-app --label project=governed-remediation'
t "dry run never changes the live container or its image tag" not called "$LIVE"
t "dry run never talks to GitHub" not called 'confirm preflight\|confirm close'
t "dry run removes the throwaway" called '^docker rm -f -v gr-deploy-app'
run login --dry-run; t "a failed login check is recorded for the decision" [ "$(cat "$T/repo/out/deploy/dry-login.rc")" = 2 ]
for f in build check-dry; do
  run $f --dry-run; t "dry run exits 1 when '$f' fails" [ $rc -eq 1 ]
done
(export SCAN_RULESETS=p/none EXPLOIT_APP=x UP_EXPECT_VERSION=1; run "" --dry-run)
t "scan settings from the shell cannot weaken the check" called '^scan .* rules=default'
for f in fetch docker; do
  run $f --dry-run; t "'$f' failing stops before any build" [ $rc -ne 0 ] && t "  (no build)" not called '^make '
done

# ---- confirmed swap, all good ----
run "" --confirm-swap; t "a good swap exits 0" [ $rc -eq 0 ]
t "the token is checked before the build" before 'confirm preflight' '^make '
t "the token reaches the check by environment" called '^token=set'
t "the token value is never on a command line or in the output" not grep -q made-up-token "$LOG" "$T/out.log"
t "the dry-run checks come before the swap" before 'confirm check .*--stage dry' '^docker tag '
t "the old container is stopped, then removed" before '^docker stop gr-juice-shop' '^docker rm .*gr-juice-shop'
t "the new image is started after the old container is gone" before '^docker rm .*gr-juice-shop' '^up '
t "the new image takes the app's tag" called '^docker tag governed-remediation/juice-shop:deploy-candidate governed-remediation/juice-shop:v20.0.0-local'
t "the live exploit runs on the real network with the defaults" called '^exploit net=default app=default --out out/deploy/live-exploit.json'
t "the live scan comes after the swap" before '^up ' '^scan .*out=live-semgrep.sarif'
t "the close comes after the live checks" before 'confirm check .*--stage live' "$CLOSE"
: > "$LOG"
(export UP_EXPECT_VERSION=9 UP_TIMEOUT=1; run "" --confirm-swap; grep -q '^up timeout=default version=default' "$LOG") \
  && check ok "health settings from the shell cannot weaken the swap" || check bad "health settings from the shell cannot weaken the swap"
run no-live --confirm-swap; t "with no running app the new one is simply started" [ $rc -eq 0 ] && t "  (nothing to remove)" not called '^docker stop gr-juice-shop'

# ---- a network belongs to one py() call (the real script, from the login check on the throwaway to the close) ----
for mode in --dry-run --confirm-swap; do
  run "" $mode
  t "$mode: the login check runs on the throwaway network" called '^docker run .*--network gr-deploy-net .*login_check'
  t "$mode: no later Python call asks for a network" [ "$(grep '^docker run .*python -m' "$LOG" | grep -c -e '--network')" = 1 ]
done

# ---- anything wrong before the swap leaves the live app alone ----
for f in preflight build check-dry; do
  run $f --confirm-swap; t "'$f' failing exits 1" [ $rc -eq 1 ]
  t "  the live app is not touched" not called "$LIVE"
  t "  the issue is not closed" not called "$CLOSE"
done
TOKEN= run "" --confirm-swap; t "no token: refused before any build" [ $rc -eq 1 ] && t "  (no build)" not called '^make '
unset TOKEN

# ---- failures during and after the swap: never close, never roll back ----
for f in stop remove tag; do
  run $f --confirm-swap; t "'$f' failing exits non-zero" [ $rc -ne 0 ]
  t "  nothing new is started" not called '^up '
  t "  the issue is not closed" not called "$CLOSE"
done
run up --confirm-swap; t "a new app that does not start exits 1" [ $rc -eq 1 ]
t "  the issue is not closed" not called "$CLOSE"
t "  there is one start attempt and no rollback" [ "$(grep -c '^up ' "$LOG")" = 1 ]
t "  the message says the app may be down and there is no rollback" says 'No rollback'
run check-live --confirm-swap; t "an attack that still works after the swap exits 1" [ $rc -eq 1 ]
t "  the issue is not closed" not called "$CLOSE"
t "  no rollback: one tag, one start" [ "$(grep -c '^docker tag \|^up ' "$LOG")" = 2 ]
t "  the message says the issue was not touched" says 'not closed and not touched'
run close --confirm-swap; t "checks pass but the close fails: exit 3" [ $rc -eq 3 ]

# ---- the Makefile gate (real make, fake script) ----
printf '#!/bin/sh\necho "deploy.sh $*" >> "$LOG"\n' > "$T/repo/scripts/deploy.sh"
mk() { : > "$LOG"; (cd "$T/repo" && "$REAL_MAKE" --no-print-directory "$@") > "$T/out.log" 2>&1; }
gate() { [ "$(cat "$LOG")" = "deploy.sh $1" ]; }
mk deploy;                    t "make deploy passes no flag" gate ""
mk deploy CONFIRM_SWAP=yes;   t "make deploy CONFIRM_SWAP=yes confirms" gate "--confirm-swap"
mk deploy CONFIRM_SWAP=no;    t "any other value does not confirm" gate ""
(export CONFIRM_SWAP=yes; mk deploy); t "CONFIRM_SWAP from the environment does not confirm" gate ""
mk deploy-dry-run CONFIRM_SWAP=yes;   t "the dry-run target can never swap" gate "--dry-run"
exit $fail
