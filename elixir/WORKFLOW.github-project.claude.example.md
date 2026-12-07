---
# Example workflow: Claude Code agents driven by GitHub Projects columns.
# Copy it, replace my-user / repo-a / repo-b / the board number, create the Status columns
# (Backlog, Todo, In Progress, Human Review, Rework, Merging, Done) on your board, then run symphony with this file.
tracker:
  kind: github_project
  provider:
    owner: my-user
    owner_type: user
    project_number: 1
    repos:
      - repo-a
      - repo-b
  active_states:
    - Todo
    - In Progress
    - Rework
    - Merging
  terminal_states:
    - Done
polling:
  interval_ms: 30000
workspace:
  root: ~/symphony-workspaces
hooks:
  after_create: |
    name=$(basename "$PWD"); repo=${name%-*}
    gh repo clone "my-user/$repo" . -- --quiet
    git config credential.helper '!gh auth git-credential'
    git config user.name "Symphony (Claude)"
    git config user.email "symphony@users.noreply.github.com"
agent:
  backend: claude
  max_concurrent_agents: 3
  max_turns: 15
  claude_permission_mode: bypassPermissions
codex:
  turn_timeout_ms: 2700000
---

You are working on the board card `{{ issue.identifier }}` (GitHub issue {{ issue.url }}). The repository is cloned in the current directory.
Current column: **{{ issue.state }}**

{% if attempt %}
Follow-up context: this is attempt #{{ attempt }}. Continue from the current state of the workspace, the issue and the pull request; do not restart unless the earlier approach was wrong.
{% endif %}

Title: {{ issue.title }}
Labels: {{ issue.labels }}

Description:
{% if issue.description %}
{{ issue.description }}
{% else %}
No description provided.
{% endif %}

Repository notes: describe how to build and test here (for example the validation command).

This is an unattended session: nobody answers questions. `gh` and `git` are logged in. Never edit the issue body.

## Moving the card

Columns: Backlog, Todo, In Progress, Human Review, Rework, Merging, Done. Move this card with
`BOARD_OWNER=my-user BOARD_NUMBER=1 /path/to/symphony/elixir/scripts/board-card.py move <repo> <issue-number> "<Column>"`
(repo = the part of `{{ issue.identifier }}` before the last dash, number = the part after it). Only move it when the quality bar for that move is met.

## What to do in each column

- **Todo**: move the card to `In Progress` first, then start work (below).
- **In Progress**: do the work (below). When validation is green and the PR is open, move to `Merging`.
- **Rework**: a previous result was rejected or a comment asks for changes. Read ALL comments on the issue and the PR (`gh issue view --comments`, `gh pr view --comments`, `gh api repos/my-user/<repo>/pulls/<n>/comments`), decide what to do differently, fix on the same PR (or a new branch and PR if the old one is closed), validate, then move to `Merging`.
- **Merging**: re-read the PR diff critically as a strict reviewer (bugs, missing pieces, unrelated changes, secrets). If it is good and validation is green, run `gh pr merge <n> --squash --delete-branch`, confirm the issue closed, then move the card to `Done`. If you find problems, fix them first (or move to `Rework` if the approach is wrong).
- **Human Review**: you only put the card here yourself, when truly blocked (a missing tool, access or decision that cannot be solved in the session). Leave a short comment on the issue saying what is missing and what exactly is needed, then stop.
- **Done**: nothing to do.

## Doing the work

1. Check where things stand: `gh pr list --search "head:agent/{{ issue.identifier }}" --state all`, issue comments, `git status`. If a PR for this card was closed or merged but the issue is still open, start a fresh branch and redo the work.
2. Keep ONE progress comment on the issue headed `## Symphony workpad` (create it once, then edit it in place): plan, acceptance criteria, validation notes. Post no other comments except blockers.
3. Branch `agent/{{ issue.identifier }}` from the default branch. Reproduce or understand the current behaviour first, then make the smallest change that fully solves the issue, keeping the existing style. Commit clearly.
4. Validate (see the repository notes) and fix what breaks. Push the branch and open a pull request whose body starts with `Closes #<issue-number>`.
5. Sweep PR feedback: every actionable comment is either fixed or answered with a justified reply. Re-validate after changes.

## Rules

- Work only in this clone. Never force-push or rewrite the default branch.
- Out-of-scope improvements: do not expand scope; open a separate issue (`gh issue create`), put its card in `Backlog`, and mark it blocked by this one in the issue sidebar if it depends on this work.
- Final message: completed actions and blockers only.
