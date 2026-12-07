#!/usr/bin/env python3
"""Move a GitHub Projects (v2) card to a Status column, for agents running under the `github_project` tracker.

  BOARD_OWNER=my-user BOARD_NUMBER=1 board-card.py move <repo> <issue-number> "<Status>"

Uses the logged-in `gh` (token needs the `project` scope). The issue is added to the board if it is not there yet.
"""
import json
import os
import subprocess
import sys

OWNER, BOARD = os.environ.get("BOARD_OWNER", ""), os.environ.get("BOARD_NUMBER", "")


def gh(*a):
    r = subprocess.run(["gh", *a], capture_output=True, text=True)
    if r.returncode:
        sys.exit(f"gh {' '.join(a[:3])} failed: {(r.stderr or r.stdout).strip()[:300]}")
    return r.stdout.strip()


def main():
    if len(sys.argv) != 5 or sys.argv[1] != "move" or not OWNER or not BOARD:
        sys.exit(__doc__)
    _, _, repo, number, status = sys.argv
    pid = gh("project", "view", BOARD, "--owner", OWNER, "--format", "json", "-q", ".id")
    fields = json.loads(gh("project", "field-list", BOARD, "--owner", OWNER, "--format", "json"))["fields"]
    field = next(f for f in fields if f["name"] == "Status")
    options = {o["name"].lower(): o["id"] for o in field["options"]}
    if status.lower() not in options:
        sys.exit(f"unknown status {status!r}; choose one of: {', '.join(o['name'] for o in field['options'])}")
    item = gh("project", "item-add", BOARD, "--owner", OWNER, "--url", f"https://github.com/{OWNER}/{repo}/issues/{number}", "--format", "json", "-q", ".id")
    gh("project", "item-edit", "--id", item, "--project-id", pid, "--field-id", field["id"], "--single-select-option-id", options[status.lower()])
    print(f"{repo}#{number} -> {status}")


main()
