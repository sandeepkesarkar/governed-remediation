"""Header check (M2-14). Reads a unified diff made with -U0 from standard input.

A tracked document carries a Version, Date or "Last updated" line near the top. If a change touches the
document's body but none of those header lines, the document is named and the check fails. It does not run
git and never reads the documents: only the diff.
"""
import fnmatch
import re
import sys

TRACKED = ("docs/PLAN.md", "docs/HLD.md", "docs/ENVIRONMENT.md", "specs/*.md")
HEADER_ROWS = 15  # a header line must be within the first 15 lines of the file
HEADER = re.compile(r"^\|\s*(Version|Date)\s*\|\s*\S|Last updated", re.I)
HUNK = re.compile(r"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@")


def tracked(path):
    """specs/*.md means the specs folder only, not deeper folders."""
    return any(fnmatch.fnmatchcase(path, p) and ("/" not in p or path.count("/") == p.count("/")) for p in TRACKED)


def parse(text):
    """{path: {"header": bool, "body": bool}} for every changed file that is not deleted."""
    files, path, old, new, in_hunk = {}, None, 0, 0, False
    for line in text.splitlines():
        if line.startswith("diff --git "):
            path, in_hunk = None, False
        elif not in_hunk and line.startswith("+++ "):
            target = line[4:]
            path = target[2:] if target.startswith("b/") else None
            if path:
                files[path] = {"header": False, "body": False}
        elif path is None or line.startswith("\\"):
            continue
        elif line.startswith("@@"):
            m = HUNK.match(line)
            if m:
                old, new, in_hunk = int(m.group(1)), int(m.group(2)), True
        elif in_hunk and line[:1] in ("+", "-"):
            if line[0] == "-":
                number, old = old, old + 1
            else:
                number, new = new, new + 1
            is_header = number <= HEADER_ROWS and bool(HEADER.search(line[1:]))
            files[path]["header" if is_header else "body"] = True
    return files


def check(text):
    """The tracked files whose body changed and whose header did not, in sorted order."""
    return sorted(p for p, f in parse(text).items() if tracked(p) and f["body"] and not f["header"])


def main(argv):
    bad = check(sys.stdin.read())
    for path in bad:
        print(f"check-doc-headers: FAILED: {path}: the body changed but no Version, Date or Last updated "
              f"line in the header did", file=sys.stderr)
    if bad:
        return 1
    print("check-doc-headers: ok. Every changed tracked document has a changed header.")
    return 0


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main(sys.argv[1:]))
