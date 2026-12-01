"""Step "deploy and confirm" (specs/M2-thin-slice.md, section 2, steps 8 and 9; plan M2-10). The decisions.

scripts/deploy.sh runs the containers and writes result files. This module reads them, says whether a stage passed,
and, only when the live stage passed, posts one evidence comment on the issue and closes it. That is the real close
that M0-17 asks for. No model call.

Stages: "dry" (a throwaway container of the new build) and "live" (the app after the swap).

A check passes only on positive proof. A missing or unreadable file never passes. The exit code of the exploit is
not enough on its own, because a crashed script also exits 1: the saved result must say the same.

If the live stage did not pass, nothing at all is sent to GitHub. The issue is left as it is.

Exit code: 0 passed, 1 not passed or refused (nothing was written), 3 a GitHub call failed while closing.

    python -m agents.deploy_agent.confirm check     --dir D --stage dry|live
    python -m agents.deploy_agent.confirm preflight --dir D --repo OWNER/NAME --issue N     (reads only)
    python -m agents.deploy_agent.confirm close     --dir D --repo OWNER/NAME --issue N
"""
import argparse
import json
import os
import sys
from dataclasses import dataclass
from pathlib import Path

from agents.common.github import GitHubClient, GitHubError
from agents.ticket_agent import sarif, ticket
from agents.verify_agent.evidence import post_comment

TOKEN_VARIABLE = "GITHUB_TOKEN"   # the ticket step's token: Issues read and write
MARKER = "<!-- gr:deploy -->"
APP_PREFIX = "app/"               # the ticket's paths are repo paths, the scan's are relative to app/
USER_AGENT = "governed-remediation-deploy-step"


class DeployError(Exception):
    """The step refuses to go on. The message says why, without tokens, rule text or code."""


@dataclass(frozen=True)
class Check:
    name: str
    ok: bool
    text: str


def _read(path):
    try:
        return path.read_text().strip()
    except (OSError, UnicodeError):
        return None


def _exit_check(d, file, name, good, bad):
    rc = _read(d / file)
    if rc == "0":
        return Check(name, True, good)
    return Check(name, False, "not run" if rc is None else f"{bad} (exit {rc})")


def check_image(d):
    built, running = _read(d / "image-id.txt"), _read(d / "live-image-id.txt")
    if built and running == built:
        return Check("Running image", True, f"the app container runs the new build, {built}")
    return Check("Running image", False, "the app container is not shown to run the new build")


def check_scan(d, stage, file, cwe):
    name = "Re-scan"
    rc = _read(d / f"{stage}-scan.rc")
    if rc is None:
        return Check(name, False, "not run")
    if rc != "0":
        return Check(name, False, f"the scan did not finish (exit {rc})")
    try:
        total, findings = sarif.parse(sarif.load(d / f"{stage}-semgrep.sarif"))
    except (sarif.SarifError, OSError, UnicodeError, AttributeError, KeyError, TypeError):
        return Check(name, False, "the scan result cannot be read")
    if total == 0:
        return Check(name, False, "the scan has no results at all. An empty scan is not accepted")
    if sarif.find_expected(findings, file, cwe):
        return Check(name, False, f"the finding is still there: {cwe} in {file}")
    locations = len({(f.file, f.line) for f in findings})
    return Check(name, True, f"Semgrep, same rules: no {cwe} result in {file} "
                             f"({total} results at {locations} other locations)")


def check_exploit(d, stage):
    name = "Re-exploit"
    rc = _read(d / f"{stage}-exploit.rc")
    if rc is None:
        return Check(name, False, "not run")
    try:
        r = json.loads(_read(d / f"{stage}-exploit.json") or "")
        control, attack = r.get("control_status"), r.get("attack_status")
        control_ok, token = r.get("control_ok"), r.get("token_received")
    except (ValueError, AttributeError):
        return Check(name, False, f"no clear result (exit {rc}, no readable result file)")
    if rc == "0" and token is True:
        return Check(name, False, f"the attack succeeded: the login SQL injection is present (attack {attack})")
    if rc == "1" and control_ok is True and token is False:
        return Check(name, True, f"the attack failed: control login {control}, attack {attack}, no token received")
    return Check(name, False, f"no clear result (exit {rc})")


def evaluate(d, stage, file, cwe):
    d = Path(d)
    if stage == "dry":
        first = [_exit_check(d, "build.rc", "Build", "a fresh image was built from main's app/", "the build failed"),
                 _exit_check(d, "dry-login.rc", "Health", "the throwaway app answers and a legitimate login works",
                             "the throwaway app did not pass the login check")]
    else:
        first = [_exit_check(d, "up.rc", "Health", "the new app answers on 127.0.0.1", "the new app did not start"),
                 check_image(d)]
    return first + [check_scan(d, stage, file, cwe), check_exploit(d, stage)]


def passed(checks):
    return bool(checks) and all(k.ok for k in checks)


def render_report(stage, checks):
    what = "dry run (throwaway container)" if stage == "dry" else "live app after the swap"
    out = [f"{what}: {'all checks passed' if passed(checks) else 'FAILED'}"]
    out += [f"  {'pass' if k.ok else 'FAIL'}  {k.name}: {k.text}" for k in checks]
    if not passed(checks):
        out.append("  The live app was not touched." if stage == "dry"
                   else "  The issue is not touched. There is no rollback: the new container is left as it is.")
    return "\n".join(out)


def preflight(client, number, file, cwe):
    """Read the issue and make sure it is the ticket for this finding. Returns its state. Writes nothing."""
    issue = client.get_issue(number)
    markers = None if "pull_request" in issue else ticket.read_markers(issue)
    if not markers or (markers[0], markers[2]) != (APP_PREFIX + file, cwe):
        raise DeployError(f"issue {number} is not the ticket for {cwe} in {APP_PREFIX}{file}")
    return issue.get("state")


def build_comment(d, checks, outcome):
    k = {c.name: c.text for c in checks}
    return "\n".join([
        MARKER,
        "## Deploy and confirm (M2-10)",
        "",
        outcome,
        "",
        f"- Rebuilt: a fresh image from `app/` on `main` at `{_read(Path(d) / 'commit.txt')}`. "
        "The app container was replaced with it, on `127.0.0.1` only.",
        f"- {k['Running image']}.",
        f"- Health: {k['Health']}.",
        f"- Re-scan: {k['Re-scan']}. The scan reads the source the image was built from, not the running container.",
        f"- Re-exploit, against the running app: {k['Re-exploit']}.",
        "",
        "No model call. Run by hand with `make deploy`. No rollback, Jenkins or automatic trigger is part of this step.",
    ])


def close(client, number, d, file, cwe):
    """Close the issue only if every live check passed. Otherwise raise before any call to GitHub."""
    checks = evaluate(d, "live", file, cwe)
    if not passed(checks):
        raise DeployError("the live checks did not all pass. The issue is not touched")
    if preflight(client, number, file, cwe) == "closed":
        post_comment(client, number, build_comment(
            d, checks, "All live checks passed. The issue was already closed before this step ran, "
                       "so this step did not close it."), MARKER)
        return f"issue {number} was already closed. The evidence comment was posted"
    _, comment_id, _ = post_comment(client, number, build_comment(
        d, checks, "All live checks passed: the fix is running. This is the real close of this issue "
                   "(M0-17 in `docs/PLAN.md`)."), MARKER)
    try:
        client.close_issue(number)
    except GitHubError:
        client.update_issue_comment(comment_id, build_comment(
            d, checks, "All live checks passed, but this step could not close the issue. It needs a person."))
        raise
    return f"issue {number} is closed, with the evidence comment"


def _fail(message, code=1):
    print(f"deploy: FAILED: {message}", file=sys.stderr)
    return code


def main(argv=None, env=None, transport=None):
    env = os.environ if env is None else env
    ap = argparse.ArgumentParser(description="Decide the deploy step's result, and close the issue if it passed.")
    ap.add_argument("command", choices=("check", "preflight", "close"))
    ap.add_argument("--dir", required=True)
    ap.add_argument("--stage", choices=("dry", "live"), default="live")
    ap.add_argument("--expect-file", required=True)
    ap.add_argument("--expect-cwe", required=True)
    ap.add_argument("--repo")
    ap.add_argument("--issue", type=int)
    args = ap.parse_args(argv)

    if args.command == "check":
        checks = evaluate(args.dir, args.stage, args.expect_file, args.expect_cwe)
        report = render_report(args.stage, checks)
        (Path(args.dir) / f"{args.stage}-report.txt").write_text(report + "\n")
        print("\n".join(f"deploy: {line}" for line in report.splitlines()))
        return 0 if passed(checks) else 1

    token = (env.get(TOKEN_VARIABLE) or "").strip()
    if not token:
        return _fail(f"{TOKEN_VARIABLE} is not set (names are in .env.example)")
    if not args.repo or not args.issue:
        return _fail("--repo and --issue are required")
    try:
        client = GitHubClient(token, args.repo, user_agent=USER_AGENT,
                              **({"transport": transport} if transport else {}))
        if args.command == "preflight":
            state = preflight(client, args.issue, args.expect_file, args.expect_cwe)
            print(f"deploy: issue {args.issue} is the ticket for this finding and is {state}")
        else:
            print(f"deploy: {close(client, args.issue, args.dir, args.expect_file, args.expect_cwe)}")
    except DeployError as e:
        return _fail(str(e))
    except GitHubError as e:
        return _fail(str(e), 3 if args.command == "close" else 1)
    return 0


if __name__ == "__main__":
    sys.exit(main())
