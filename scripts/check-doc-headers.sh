#!/bin/sh
# Header check (plan M2-14). Compares this branch with main. For the tracked documents (docs/PLAN.md,
# docs/HLD.md, docs/ENVIRONMENT.md and specs/*.md), if the body changed and no Version, Date or "Last updated"
# line in the header changed, it names the file and fails. README.md has no such header and is not checked.
#
# git runs on the Mac and makes a diff of text only. The diff goes to a labelled container with no network and
# no credentials, which reads it from standard input and runs agents/common/doc_headers.py (mounted read-only).
#
# BASE: the commit to compare with. Default: origin/main if it exists, else main. The comparison starts at the
# common ancestor of BASE and the working tree, so uncommitted edits count too.
# REPO_DIR: the repository to check. Default: this one. (The tests use a throwaway repository.)
#
# Exit 0: every changed tracked document has a changed header. Exit 1: at least one does not.
# Exit 2: nothing was checked (no base found, git or the container failed).
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
PY_IMAGE=${PY_IMAGE:-$(sed -n 's/^PY_IMAGE="\(.*\)"$/\1/p' scan/python.conf)}
cd "${REPO_DIR:-$ROOT}" || { echo "check-doc-headers: FAILED: no such folder: $REPO_DIR. Nothing was checked." >&2; exit 2; }

if [ -n "${BASE:-}" ]; then base=$BASE
elif git rev-parse -q --verify origin/main >/dev/null 2>&1; then base=origin/main
else base=main; fi
git rev-parse -q --verify "$base^{commit}" >/dev/null 2>&1 || { echo "check-doc-headers: FAILED: no base commit '$base' to compare with. Nothing was checked." >&2; exit 2; }
fork=$(git merge-base "$base" HEAD 2>/dev/null) || { echo "check-doc-headers: FAILED: '$base' and HEAD share no history. Nothing was checked." >&2; exit 2; }

d=$(mktemp "${TMPDIR:-/tmp}/doc-headers.XXXXXX") || exit 2
trap 'rm -f "$d"' EXIT
git diff -U0 --no-color --no-ext-diff --no-renames "$fork" -- docs/PLAN.md docs/HLD.md docs/ENVIRONMENT.md 'specs/*.md' > "$d" \
  || { echo "check-doc-headers: FAILED: git diff failed. Nothing was checked." >&2; exit 2; }

docker run -i --rm --label project=governed-remediation --network none -e PYTHONDONTWRITEBYTECODE=1 \
  -v "$ROOT/agents:/repo/agents:ro" -w /repo "$PY_IMAGE" python -m agents.common.doc_headers < "$d"
rc=$?
[ "$rc" -le 1 ] || { echo "check-doc-headers: FAILED: the container failed (exit $rc). Nothing was checked." >&2; exit 2; }
exit "$rc"
