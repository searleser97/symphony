# Claude Code + GitHub Projects: getting started

This fork adds a Claude Code agent backend (`agent.backend: claude`) and a GitHub Projects (v2) tracker
(`tracker.kind: github_project`). Reference documentation for both is in `elixir/README.md`; this page is the quick start.

1. Create a GitHub Project (v2) with a **Status** single-select field: `Backlog, Todo, In Progress, Human Review, Rework, Merging, Done`.
2. Copy `elixir/WORKFLOW.github-project.claude.example.md` and fill in your user, repositories and board number.
3. Log in with `gh auth login` (add the `project` scope: `gh auth refresh -s project`), then
   `export GITHUB_TOKEN=$(gh auth token)` and run
   `./bin/symphony --i-understand-that-this-will-be-running-without-the-usual-guardrails ./your-workflow.md`.
4. Put cards in `Todo`. Agents move their own cards (`elixir/scripts/board-card.py`), open pull requests and merge them.
   Mark a card "blocked by" another issue in the GitHub issue sidebar to make it wait.

The agent runs `claude -p` with all permissions (`bypassPermissions`) and your `gh` login: use it in trusted environments only.
