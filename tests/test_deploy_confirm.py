"""Tests for the deploy step's decision module (M2-10). Nothing runs: result files are written to a temp folder and
GitHub is faked. The token below is a made-up marker; tests check it never comes out."""
import json

import pytest

from agents.common.github import GitHubClient, GitHubError
from agents.deploy_agent import confirm as c

TOKEN = "ghp_FAKETOKENMARKER1234567890"
SHA = "a" * 40
IMAGE = "sha256:" + "b" * 64
FILE, CWE = "routes/login.ts", "CWE-89"
REPO = "o/r"


def sarif(*findings, message="secret rule text"):
    rules = [{"id": f"r{i}", "properties": {"tags": [cwe]}} for i, (_, _, cwe) in enumerate(findings)]
    results = [{"ruleId": f"r{i}", "level": "error", "message": {"text": message},
                "locations": [{"physicalLocation": {"artifactLocation": {"uri": f}, "region": {"startLine": ln}}}]}
               for i, (f, ln, _) in enumerate(findings)]
    return json.dumps({"runs": [{"tool": {"driver": {"rules": rules}}, "results": results}]})


GONE = sarif(("routes/other.ts", 3, "CWE-79"), ("routes/search.ts", 23, "CWE-89"))
PRESENT = sarif(("routes/login.ts", 34, "CWE-89"))
BLOCKED = {"control_ok": True, "control_status": 401, "attack_status": 401, "token_received": False}
OPENED = {"control_ok": True, "control_status": 401, "attack_status": 200, "token_received": True}


def results(d, stage="live", scan=(0, GONE), exploit=(1, BLOCKED)):
    """Write a complete, passing set of result files, then apply the changes."""
    files = {"commit.txt": SHA, "build.rc": "0", "image-id.txt": IMAGE, "dry-login.rc": "0",
             "up.rc": "0", "live-image-id.txt": IMAGE}
    for name, text in files.items():
        put(d, name, text)
    for (rc, body), stem, name in ((scan, f"{stage}-scan", f"{stage}-semgrep.sarif"),
                                   (exploit, f"{stage}-exploit", f"{stage}-exploit.json")):
        if rc is not None:
            (d / f"{stem}.rc").write_text(f"{rc}\n")
        if body is not None:
            (d / name).write_text(body if isinstance(body, str) else json.dumps(body))


def put(d, name, text):
    (d / name).write_text(text + "\n")


# ---------- the decision ----------

@pytest.mark.parametrize("stage", ["dry", "live"])
def test_all_checks_pass(tmp_path, stage):
    results(tmp_path, stage)
    checks = c.evaluate(tmp_path, stage, FILE, CWE)
    assert c.passed(checks), checks


@pytest.mark.parametrize("scan, word", [
    ((0, PRESENT), "still"),
    ((1, GONE), "did not finish"),
    ((None, GONE), "not run"),
    ((0, None), "cannot be read"),
    ((0, "not json"), "cannot be read"),
    ((0, json.dumps({"runs": [{"tool": {"driver": {"rules": []}}, "results": []}]})), "no results"),
])
def test_scan_must_show_the_finding_gone(tmp_path, scan, word):
    results(tmp_path, scan=scan)
    checks = c.evaluate(tmp_path, "live", FILE, CWE)
    assert not c.passed(checks)
    assert any(word in k.text for k in checks if not k.ok), checks


@pytest.mark.parametrize("exploit, word", [
    ((0, OPENED), "succeeded"),
    ((2, {"control_ok": False}), "no clear result"),
    ((3, None), "no clear result"),
    ((None, None), "not run"),
    ((1, None), "no clear result"),                 # a crash also exits 1: the exit code alone is not proof
    ((1, "not json"), "no clear result"),
    ((1, "[]"), "no clear result"),
    ((1, {**BLOCKED, "control_ok": False}), "no clear result"),
    ((1, {**BLOCKED, "token_received": True}), "no clear result"),
    ((1, {"control_ok": True}), "no clear result"),
])
def test_exploit_must_show_a_failed_attack(tmp_path, exploit, word):
    results(tmp_path, exploit=exploit)
    checks = c.evaluate(tmp_path, "live", FILE, CWE)
    assert not c.passed(checks)
    assert any(word in k.text for k in checks if not k.ok), checks


@pytest.mark.parametrize("stage, change", [
    ("dry", {"build.rc": "2"}),
    ("dry", {"dry-login.rc": "1"}),
    ("live", {"up.rc": "1"}),
    ("live", {"live-image-id.txt": "sha256:" + "c" * 64}),   # the running container is not the new build
    ("live", {"live-image-id.txt": ""}),
])
def test_each_stage_has_its_own_start_checks(tmp_path, stage, change):
    results(tmp_path, stage)
    for name, text in change.items():
        put(tmp_path, name, text)
    assert not c.passed(c.evaluate(tmp_path, stage, FILE, CWE))


def test_missing_files_never_pass(tmp_path):
    for stage in ("dry", "live"):
        checks = c.evaluate(tmp_path, stage, FILE, CWE)
        assert checks and not any(k.ok for k in checks)


def test_report_says_pass_or_fail_and_never_copies_rule_text(tmp_path):
    results(tmp_path)
    good = c.render_report("live", c.evaluate(tmp_path, "live", FILE, CWE))
    assert "all checks passed" in good and "secret rule text" not in good
    results(tmp_path, exploit=(0, OPENED))
    bad = c.render_report("live", c.evaluate(tmp_path, "live", FILE, CWE))
    assert "FAILED" in bad and "issue is not touched" in bad
    dry = c.render_report("dry", c.evaluate(tmp_path, "dry", FILE, CWE))
    assert "FAILED" in dry and "live app was not touched" in dry


# ---------- GitHub: faked ----------

class FakeGitHub:
    def __init__(self, state="open", marker=f"<!-- gr:fingerprint app/{FILE}:34:{CWE} -->", comments=(),
                 fail=None, close_answer="closed", pull_request=False):
        self.issue = {"number": 3, "state": state, "body": marker}
        if pull_request:
            self.issue["pull_request"] = {}
        self.comments, self.fail, self.close_answer = list(comments), fail, close_answer
        self.calls = []

    def __call__(self, method, url, headers, body):
        path = url.split("api.github.com", 1)[1].split("?")[0]
        payload = json.loads(body) if body else None
        self.calls.append((method, path, payload))
        if self.fail and self.fail == (method, path):
            return 403, {}
        if method == "GET" and path.endswith("/comments"):
            return 200, self.comments
        if method == "GET":
            return 200, self.issue
        if method == "POST":
            self.comments.append({"id": 7, "body": payload["body"], "html_url": "u"})
            return 201, self.comments[-1]
        if "/comments/" in path:
            self.comments[0]["body"] = payload["body"]
            return 200, self.comments[0]
        self.issue["state"] = self.close_answer
        return 200, self.issue

    def writes(self):
        return [(m, p) for m, p, _ in self.calls if m != "GET"]


def client(fake):
    return GitHubClient(TOKEN, REPO, transport=fake)


def test_close_issue_sends_a_completed_close():
    fake = FakeGitHub()
    client(fake).close_issue(3)
    assert fake.calls == [("PATCH", "/repos/o/r/issues/3", {"state": "closed", "state_reason": "completed"})]


def test_close_issue_raises_if_github_leaves_it_open():
    with pytest.raises(GitHubError):
        client(FakeGitHub(close_answer="open")).close_issue(3)


def test_success_comments_then_closes(tmp_path):
    results(tmp_path)
    fake = FakeGitHub()
    message = c.close(client(fake), 3, tmp_path, FILE, CWE)
    assert fake.writes() == [("POST", "/repos/o/r/issues/3/comments"), ("PATCH", "/repos/o/r/issues/3")]
    assert fake.issue["state"] == "closed" and "closed" in message
    body = fake.comments[0]["body"]
    for part in (c.MARKER, SHA, IMAGE, "M0-17", "Re-scan", "Re-exploit", "401", "No rollback"):
        assert part in body, part
    assert "secret rule text" not in body and TOKEN not in body


@pytest.mark.parametrize("change", [{"exploit": (0, OPENED)}, {"scan": (0, PRESENT)}, {"exploit": (2, None)}])
def test_a_failed_check_makes_no_github_call_at_all(tmp_path, change):
    results(tmp_path, **change)
    fake = FakeGitHub()
    with pytest.raises(c.DeployError):
        c.close(client(fake), 3, tmp_path, FILE, CWE)
    assert fake.calls == []


def test_dry_run_results_alone_cannot_close(tmp_path):
    results(tmp_path, "dry")
    (tmp_path / "up.rc").unlink()
    (tmp_path / "live-image-id.txt").unlink()
    fake = FakeGitHub()
    with pytest.raises(c.DeployError):
        c.close(client(fake), 3, tmp_path, FILE, CWE)
    assert fake.calls == []


@pytest.mark.parametrize("kw", [
    {"marker": "no marker"},
    {"marker": "<!-- gr:fingerprint app/routes/search.ts:23:CWE-89 -->"},
    {"marker": f"<!-- gr:fingerprint app/{FILE}:34:CWE-79 -->"},
    {"pull_request": True},
])
def test_the_wrong_issue_is_never_written_to(tmp_path, kw):
    results(tmp_path)
    fake = FakeGitHub(**kw)
    with pytest.raises(c.DeployError):
        c.close(client(fake), 3, tmp_path, FILE, CWE)
    assert fake.writes() == []


def test_an_already_closed_issue_gets_the_evidence_and_is_not_closed_again(tmp_path):
    results(tmp_path)
    fake = FakeGitHub(state="closed")
    message = c.close(client(fake), 3, tmp_path, FILE, CWE)
    assert fake.writes() == [("POST", "/repos/o/r/issues/3/comments")]
    assert "already closed" in message and "already closed" in fake.comments[0]["body"]


def test_a_second_run_updates_the_comment(tmp_path):
    results(tmp_path)
    fake = FakeGitHub(comments=[{"id": 7, "body": c.MARKER + " old", "html_url": "u"}])
    c.close(client(fake), 3, tmp_path, FILE, CWE)
    assert fake.writes()[0] == ("PATCH", "/repos/o/r/issues/comments/7")
    assert len(fake.comments) == 1


def test_if_the_comment_fails_the_issue_stays_open(tmp_path):
    results(tmp_path)
    fake = FakeGitHub(fail=("POST", "/repos/o/r/issues/3/comments"))
    with pytest.raises(GitHubError):
        c.close(client(fake), 3, tmp_path, FILE, CWE)
    assert fake.issue["state"] == "open"


def test_if_the_close_fails_the_comment_is_corrected(tmp_path):
    results(tmp_path)
    fake = FakeGitHub(fail=("PATCH", "/repos/o/r/issues/3"))
    with pytest.raises(GitHubError):
        c.close(client(fake), 3, tmp_path, FILE, CWE)
    assert "could not close" in fake.comments[0]["body"]


# ---------- command line ----------

def run(tmp_path, command, *extra, fake=None, env=None):
    argv = [command, "--dir", str(tmp_path), "--expect-file", FILE, "--expect-cwe", CWE, *extra]
    return c.main(argv, env={"GITHUB_TOKEN": TOKEN} if env is None else env, transport=fake)


def test_main_check(tmp_path, capsys):
    results(tmp_path, "dry")
    assert run(tmp_path, "check", "--stage", "dry", env={}) == 0   # needs no token
    results(tmp_path, "dry", exploit=(0, OPENED))
    assert run(tmp_path, "check", "--stage", "dry", env={}) == 1
    assert "FAILED" in capsys.readouterr().out
    assert "FAILED" in (tmp_path / "dry-report.txt").read_text()


def test_main_preflight(tmp_path, capsys):
    fake = FakeGitHub()
    assert run(tmp_path, "preflight", "--repo", REPO, "--issue", "3", fake=fake) == 0
    assert fake.writes() == [] and "open" in capsys.readouterr().out
    assert run(tmp_path, "preflight", "--repo", REPO, "--issue", "3", fake=FakeGitHub(marker="x")) == 1


def test_main_close(tmp_path):
    results(tmp_path)
    fake = FakeGitHub()
    assert run(tmp_path, "close", "--repo", REPO, "--issue", "3", fake=fake) == 0
    assert fake.issue["state"] == "closed"


@pytest.mark.parametrize("command", ["preflight", "close"])
def test_main_needs_a_token_and_never_prints_it(tmp_path, capsys, command):
    results(tmp_path)
    assert run(tmp_path, command, "--repo", REPO, "--issue", "3", env={}) == 1
    fake = FakeGitHub(fail=("GET", "/repos/o/r/issues/3"))
    assert run(tmp_path, command, "--repo", REPO, "--issue", "3", fake=fake) == (3 if command == "close" else 1)
    assert TOKEN not in "".join(capsys.readouterr())


@pytest.mark.parametrize("extra", [(), ("--repo", REPO)])
def test_main_needs_repo_and_issue(tmp_path, extra):
    assert run(tmp_path, "close", *extra) == 1
