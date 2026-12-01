"""Tests for the header check (M2-14). It reads a git diff made with -U0 and names tracked docs whose body
changed while their Version/Date/"Last updated" header lines did not. Nothing here runs git."""
import pytest

from agents.common import doc_headers as dh


def diff(path, *hunks, new=False, deleted=False):
    """One file's diff. Each hunk is (old_start, new_start, [lines starting with + or -])."""
    out = [f"diff --git a/{path} b/{path}"]
    if new:
        out += ["new file mode 100644", "--- /dev/null", f"+++ b/{path}"]
    elif deleted:
        out += ["deleted file mode 100644", f"--- a/{path}", "+++ /dev/null"]
    else:
        out += [f"--- a/{path}", f"+++ b/{path}"]
    for old, newn, lines in hunks:
        minus = sum(1 for x in lines if x.startswith("-"))
        plus = sum(1 for x in lines if x.startswith("+"))
        out.append(f"@@ -{old},{minus} +{newn},{plus} @@")
        out += lines
    return "\n".join(out) + "\n"


BODY = (120, 120, ["-old body line", "+new body line"])
VERSION = (5, 5, ["-| Version | 0.30 |", "+| Version | 0.31 |"])
DATE = (6, 6, ["-| Date | 2026-11-25 |", "+| Date | 2026-12-01 |"])
LAST_UPDATED = (3, 3, ["-Last updated on 2026-11-25.", "+Last updated on 2026-12-01."])


def test_todays_bug_body_edit_without_header_fails():
    assert dh.check(diff("docs/HLD.md", BODY)) == ["docs/HLD.md"]


def test_body_edit_with_version_bump_passes():
    assert dh.check(diff("docs/HLD.md", VERSION, BODY)) == []


def test_body_edit_with_date_change_only_passes():
    assert dh.check(diff("specs/M2-thin-slice.md", DATE, BODY)) == []


def test_last_updated_line_counts_as_header():
    assert dh.check(diff("docs/ENVIRONMENT.md", LAST_UPDATED, BODY)) == []


def test_header_only_change_passes():
    assert dh.check(diff("docs/PLAN.md", VERSION, DATE)) == []


def test_each_tracked_path_is_checked():
    for path in ("docs/PLAN.md", "docs/HLD.md", "docs/ENVIRONMENT.md", "specs/M2-thin-slice.md", "specs/other.md"):
        assert dh.check(diff(path, BODY)) == [path]


def test_untracked_paths_are_ignored():
    for path in ("README.md", "docs/spikes/S1.md", "docs/images/src/a.mmd", "specs/sub/deep.md", "app/README.md", "CLAUDE.md"):
        assert dh.check(diff(path, BODY)) == []


def test_each_failing_file_is_named_and_others_pass():
    text = diff("docs/PLAN.md", VERSION, BODY) + diff("docs/HLD.md", BODY) + diff("specs/a.md", BODY)
    assert dh.check(text) == ["docs/HLD.md", "specs/a.md"]


def test_table_that_looks_like_a_header_lower_down_is_body():
    # A row below line 15 that reads like a Date row is still body, not header.
    low = (200, 200, ["-| Date | 2026-11-01 |", "+| Date | 2026-12-01 |"])
    assert dh.check(diff("docs/PLAN.md", low)) == ["docs/PLAN.md"]


def test_change_log_table_header_is_not_a_header_line():
    row = (290, 290, ["-| Date | Change |", "+| Date | What changed |"])
    assert dh.check(diff("docs/PLAN.md", row)) == ["docs/PLAN.md"]


def test_deleted_lines_in_header_count_on_the_old_side():
    gone = (5, 4, ["-| Version | 0.30 |"])
    assert dh.check(diff("docs/PLAN.md", gone, BODY)) == []


def test_new_file_with_a_header_passes_and_without_fails():
    with_header = diff("specs/new.md", (0, 1, ["+# Spec", "+| Date | 2026-12-01 |", "+text"]), new=True)
    without = diff("specs/new.md", (0, 1, ["+# Spec", "+text"]), new=True)
    assert dh.check(with_header) == []
    assert dh.check(without) == ["specs/new.md"]


def test_deleted_file_is_ignored():
    assert dh.check(diff("specs/old.md", (1, 0, ["-# Spec", "-text"]), deleted=True)) == []


def test_no_newline_marker_is_ignored():
    text = diff("docs/PLAN.md", VERSION, BODY) + "\\ No newline at end of file\n"
    assert dh.check(text) == []


def test_empty_diff_passes():
    assert dh.check("") == []


def test_hunk_header_without_counts():
    text = "diff --git a/docs/HLD.md b/docs/HLD.md\n--- a/docs/HLD.md\n+++ b/docs/HLD.md\n@@ -120 +120 @@\n-a\n+b\n"
    assert dh.check(text) == ["docs/HLD.md"]


def test_lines_before_any_file_are_ignored():
    assert dh.check("-stray\n+stray\n") == []


def test_main_exit_codes_and_messages(capsys, monkeypatch):
    import io

    monkeypatch.setattr("sys.stdin", io.StringIO(diff("docs/HLD.md", BODY)))
    assert dh.main([]) == 1
    err = capsys.readouterr().err
    assert "docs/HLD.md" in err and "header" in err

    monkeypatch.setattr("sys.stdin", io.StringIO(diff("docs/HLD.md", VERSION, BODY)))
    assert dh.main([]) == 0
    assert "ok" in capsys.readouterr().out


def test_removed_line_that_starts_with_dashes_is_body_not_a_file_marker():
    text = diff("docs/HLD.md", VERSION, (120, 120, ["--- a rule", "+++ b rule"]))
    assert dh.check(text) == []
    assert dh.parse(text)["docs/HLD.md"]["body"] is True
