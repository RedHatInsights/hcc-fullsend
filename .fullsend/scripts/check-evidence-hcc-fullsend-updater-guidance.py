#!/usr/bin/env python3
"""Checks the lines that a result of the hcc-fullsend-updater-guidance agent cites.

Usage: check-evidence-hcc-fullsend-updater-guidance.py RESULT REPO

RESULT is the JSON result of the agent. It must match the schema already. REPO is the clone
that the pre-script made. Each cited line must name a file of REPO, and a text that is on that
line of the file. Says where a misplaced text is, and exits 1.

Two callers: the validation script, on the runner, and the agent itself before it finishes, on
the copy that the pre-script puts in its input folder.
"""
import json, os, sys

result_path, repo = sys.argv[1], os.path.realpath(sys.argv[2])
with open(result_path, encoding="utf-8") as f:
    result = json.load(f)

errors = []

def lines_of(path):
    """The lines of a file of the clone, or None when it is not a file inside the clone."""
    # The path as Git writes it, with no empty part, "." or "..": the comment links to it.
    if any(part in ("", ".", "..") for part in path.split("/")):
        return None
    full = os.path.realpath(os.path.join(repo, path))
    if not full.startswith(repo + os.sep) or not os.path.isfile(full):
        return None
    # A line ends at "\n" only, as for `grep -n` and for a link to a line on GitHub.
    with open(full, encoding="utf-8", errors="replace", newline="\n") as f:
        return f.read().split("\n")

for part in ("before_merge", "after_merge", "checked"):
    for i, item in enumerate(result.get(part, [])):
        for j, ev in enumerate(item.get("evidence", [])):
            where = f"{part}[{i}].evidence[{j}]"
            path, line, text = ev["path"], ev["line"], ev["text"].strip()
            lines = lines_of(path)
            if lines is None:
                errors.append(f"{where}: no file {path!r} in the repository. Give the path from the root of the repository.")
            elif not text:
                errors.append(f"{where}: the text is empty.")
            elif line > len(lines) or text not in lines[line - 1]:
                found = [n for n, content in enumerate(lines, 1) if text in content]
                if found:
                    shown = ", ".join(str(n) for n in found[:5])
                    errors.append(f"{where}: the text is not on line {line} of {path}. It is on line {shown}.")
                else:
                    errors.append(f"{where}: the text is not in {path}. Copy one line of the file as it is, or a part of one line.")

if errors:
    print("FAIL: the result cites lines that are not in the repository")
    for e in errors[:20]:
        print("  " + e)
    sys.exit(1)
print("PASS: every cited line is in the repository")
