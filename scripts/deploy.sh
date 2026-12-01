#!/bin/sh
# Step "deploy and confirm" (specs/M2-thin-slice.md, section 2, steps 8 and 9; plan M2-10). NO model call, no cost.
#
# Usage: scripts/deploy.sh --dry-run        (make deploy-dry-run)
#        scripts/deploy.sh --confirm-swap   (make deploy CONFIRM_SWAP=yes)   REPLACES THE LIVE APP
#        scripts/deploy.sh                  refuses: prints what it would do and how to confirm. Touches nothing.
#
# The live swap needs the owner's go-ahead every time (plan M2-10, M0-17). There is no setting that gives it for
# more than one run: only the flag on the command line.
#
#   1. preflight  (swap only) The issue is read with GITHUB_TOKEN and must be the ticket for the finding.
#   2. build      origin/main's app/ is exported with "git archive" (never the working tree) and built with the
#                 same pins as "make build-app", into a candidate image.
#   3. dry checks A throwaway container of it on its OWN internal network (no route out, no published port):
#                 health and a legitimate login, the Semgrep scan of the exported app/, and the exploit.
#                 A dry run ends here. A swap goes on only if every check passed.
#   4. swap       gr-juice-shop is stopped and removed, the candidate takes the app's image tag, and
#                 scripts/up.sh starts it (same name, same loopback port, same label) and waits for the API.
#   5. confirm    The scan again, and the exploit against the running app.
#   6. close      Only if every live check passed: one evidence comment on the issue, then the issue is closed
#                 (agents/deploy_agent/confirm.py). Otherwise nothing is sent to GitHub.
#
# THERE IS NO ROLLBACK. If anything fails after the old container is removed, the script says so and stops.
#
# Exit code: 0 passed, 1 a check or a step failed, 2 refused (no confirmation), 3 the live checks passed but the
# issue could not be commented on or closed.
set -u
cd "$(dirname "$0")/.."

refuse() {
  cat >&2 <<'MSG'
deploy: refused. Replacing the live app needs your go-ahead each time. Nothing was touched.

With the confirmation, this step would:
  1. build a fresh image from app/ on main and check it in a throwaway container (health, scan, exploit)
  2. if those pass: stop and remove the running gr-juice-shop container
  3. start the new image in its place (same name, 127.0.0.1:3000, same label)
  4. re-run the scan, and the exploit against the live app
  5. if the attack fails and the finding is gone: comment on issue 3 and close it
There is no rollback: if the new app fails, the old container is already gone.

To confirm:        make deploy CONFIRM_SWAP=yes
To try it safely:  make deploy-dry-run     (never touches the live app)
MSG
  exit 2
}

[ $# -eq 1 ] || refuse
case "$1" in
  --dry-run) SWAP=0;;
  --confirm-swap) SWAP=1;;
  *) refuse;;
esac

. scripts/isolation.sh   # env_value
. scan/semgrep.conf
# Settings that the step scripts read from the environment. None may weaken or redirect a check here.
unset SCAN_APP SCAN_OUT_DIR SCAN_OUTPUT_FILE SCAN_NO_EXPECT SCAN_RULESETS SCAN_EXPECT_FILE SCAN_EXPECT_CWE \
  EXPLOIT_NETWORK EXPLOIT_APP UP_TIMEOUT UP_EXPECT_VERSION PYNET
PY_IMAGE=${PY_IMAGE:-$(sed -n 's/^PY_IMAGE="\(.*\)"$/\1/p' scan/python.conf)}
LABEL='project=governed-remediation'
ISSUE=3
D=out/deploy
LIVE=gr-juice-shop
LIVE_IMAGE=governed-remediation/juice-shop:v20.0.0-local   # the image compose.yaml runs
CANDIDATE=governed-remediation/juice-shop:deploy-candidate
NET=gr-deploy-net; APPC=gr-deploy-app
OLD_REMOVED=0

say() { echo "deploy: $*"; }
die() { echo "deploy: FAILED: $*" >&2; exit 1; }

clear_throwaway() {
  docker rm -f -v "$APPC" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  true
}
cleanup() {
  clear_throwaway
  docker image rm "$CANDIDATE" >/dev/null 2>&1   # after a swap this only drops the extra tag
  rm -rf "$D/main"
  true
}

docker info >/dev/null 2>&1 || die "Docker is not running. Start Rancher Desktop: rdctl start"
trap cleanup EXIT
trap 'if [ "$OLD_REMOVED" = 1 ]; then echo "deploy: interrupted after the old container was removed. Check it with: make list" >&2; fi; exit 1' INT TERM

# Our own Python tooling runs in the pinned container.
py() {   # no token. "--net NAME" as the first two arguments puts this one call on that network (the login check
         # must reach the throwaway app). Not a variable: in sh, one set in front of a function call can stay set.
  _net=""
  if [ "${1:-}" = --net ]; then _net=$2; shift 2; fi
  docker run --rm --label "$LABEL" ${_net:+--network "$_net"} -e PYTHONDONTWRITEBYTECODE=1 \
    -v "$PWD/agents:/repo/agents:ro" -v "$PWD/$D:/repo/$D" -w /repo "$PY_IMAGE" python -m "$@"
}
pyt() {  # with the GitHub token, by name only
  GITHUB_TOKEN=$(env_value GITHUB_TOKEN) docker run --rm --label "$LABEL" -e GITHUB_TOKEN -e PYTHONDONTWRITEBYTECODE=1 \
    -v "$PWD/agents:/repo/agents:ro" -v "$PWD/$D:/repo/$D" -w /repo "$PY_IMAGE" python -m "$@"
}
confirm() {  # py or pyt, the command, then its arguments
  _run=$1; _cmd=$2; shift 2
  "$_run" agents.deploy_agent.confirm "$_cmd" --dir "$D" \
    --expect-file "$EXPECT_FILE_DEFAULT" --expect-cwe "$EXPECT_CWE_DEFAULT" "$@"
}
scan_main() {  # stage
  SCAN_APP="$D/main/app" SCAN_OUT_DIR="$D" SCAN_OUTPUT_FILE="$1-semgrep.sarif" SCAN_NO_EXPECT=1 \
    scripts/scan.sh > "$D/$1-scan.log" 2>&1
  echo $? > "$D/$1-scan.rc"
  tail -n 2 "$D/$1-scan.log"
}
live_state() { docker container inspect -f '{{.Id}} {{.State.StartedAt}}' "$LIVE" 2>/dev/null; }

rm -rf "$D"; mkdir -p "$D"
clear_throwaway
git fetch -q origin main 2>/dev/null || die "cannot fetch origin/main"
SHA=$(git rev-parse origin/main) || die "cannot read origin/main"
echo "$SHA" > "$D/commit.txt"

# ---- 1. preflight (swap only): find a GitHub problem before anything is built or touched ----
if [ "$SWAP" = 1 ]; then
  [ -n "$(env_value GITHUB_TOKEN)" ] || die "GITHUB_TOKEN is not set (names are in .env.example). Nothing was touched"
  remote=$(git remote get-url origin 2>/dev/null) || die "no git remote named origin"
  repo=$(printf '%s' "$remote" | sed -e 's#^git@github.com:##' -e 's#^https://github.com/##' -e 's#\.git$##')
  confirm pyt preflight --repo "$repo" --issue "$ISSUE" || die "the issue check failed. Nothing was touched"
fi
BEFORE=$(live_state)

# ---- 2. build ----
mkdir -p "$D/main"
git archive "$SHA" app | tar -x -C "$D/main" || die "cannot export main's app/"
say "building a fresh image from app/ on main at $SHA (several minutes)"
make --no-print-directory build-app JS_IMAGE="$CANDIDATE" APP_DIR="$D/main/app" > "$D/build.log" 2>&1
echo $? > "$D/build.rc"
[ "$(cat "$D/build.rc")" = 0 ] || die "the build failed (log: $D/build.log). The live app was not touched"

# ---- 3. dry checks on a throwaway ----
say "starting the throwaway app on its own internal network (no route out, no published port)"
docker network create --internal --label "$LABEL" "$NET" >/dev/null || die "cannot create the throwaway network"
docker run -d --name "$APPC" --label "$LABEL" --network "$NET" --network-alias juice-shop-prod \
  --cap-drop ALL --security-opt no-new-privileges --memory 1g --pids-limit 512 "$CANDIDATE" >/dev/null \
  || die "cannot start the throwaway app"
py --net "$NET" agents.verify_agent.login_check --out "$D/dry-login.json" --wait 120
echo $? > "$D/dry-login.rc"
say "scanning main's app/ (same Semgrep step as make scan)"
scan_main dry
EXPLOIT_NETWORK="$NET" EXPLOIT_APP="$APPC" scripts/exploit.sh --out "$D/dry-exploit.json"
echo $? > "$D/dry-exploit.rc"
confirm py check --stage dry; DRY_RC=$?
clear_throwaway

if [ "$SWAP" = 0 ]; then
  if [ "$BEFORE" = "$(live_state)" ]; then say "the live app container was not touched"
  else echo "deploy: WARNING: the live app container changed during this run" >&2; fi
  [ "$DRY_RC" = 0 ] || die "the dry run did not pass"
  say "dry run passed. Nothing was deployed and nothing was sent to GitHub"
  exit 0
fi
[ "$DRY_RC" = 0 ] || die "the new build did not pass in the throwaway, so there is no swap. The live app was not touched"

# ---- 4. swap ----
docker image inspect -f '{{.Id}}' "$CANDIDATE" > "$D/image-id.txt" || die "cannot read the new image. The live app was not touched"
if [ -n "$(live_state)" ]; then
  say "swap: stopping and removing $LIVE"
  docker stop "$LIVE" >/dev/null || die "cannot stop $LIVE. Nothing new was started"
  docker rm "$LIVE" >/dev/null || die "cannot remove $LIVE (it may be stopped: run make up). Nothing new was started"
else
  say "swap: $LIVE is not running, so there is nothing to remove"
fi
OLD_REMOVED=1
docker tag "$CANDIDATE" "$LIVE_IMAGE" \
  || die "cannot tag the new image. The app is down. No rollback: make up starts the previous image"
say "swap: starting the new image as $LIVE"
scripts/up.sh
echo $? > "$D/up.rc"
[ "$(cat "$D/up.rc")" = 0 ] \
  || die "the new app did not start. The app is down and the issue is not closed and not touched. No rollback is attempted"
docker inspect -f '{{.Image}}' "$LIVE" > "$D/live-image-id.txt"

# ---- 5. confirm on the live app ----
say "re-scanning main's app/"
scan_main live
say "running the exploit against the live app"
scripts/exploit.sh --out "$D/live-exploit.json"
echo $? > "$D/live-exploit.rc"
confirm py check --stage live \
  || die "the live checks did not pass. Issue $ISSUE is not closed and not touched. The new container stays up (make down stops it). No rollback is attempted"

# ---- 6. close ----
confirm pyt close --repo "$repo" --issue "$ISSUE" \
  || { echo "deploy: FAILED: the live checks passed, but issue $ISSUE could not be commented on or closed. Check it on GitHub" >&2; exit 3; }
say "done. The fix is deployed, confirmed and recorded on issue $ISSUE"
