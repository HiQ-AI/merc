# Detached engines (`codex` / `gemini`), presets, worktrees, and observability

Read this reference when running `--engine codex` or `--engine gemini`, managing presets or git worktrees, or monitoring workers with `tail`, `stop`, `msg watch --all`, `top`, and `stats`.

## Engine contracts

| Engine | Execution | Session record | `compact` | `stop` |
| --- | --- | --- | --- | --- |
| `codex` | Detached `codex exec --json` (turn 1) / `codex exec resume --json` (turn 2+) | 5 lines (`codex`, `dir`, `thread_id|-`, `launch_id`, `codex`) | Rejected | Kills active turn PID, preserves `thread_id` |
| `gemini` | Detached `gemini --output-format stream-json` (turn 1) / `--resume <id>` (turn 2+) | 5 lines (`gemini`, `dir`, `session_id|-`, `launch_id`, `gemini`) | Rejected | Kills active turn PID, preserves `session_id` |

Both write compatible `turn-<name>.json` and append single-line records to `turns-<name>.jsonl` (including `exit_code`, `duration_ms`, `retries`, and `usage`), so `send`, `read`, `wait`, `resume`, `list`, `clear`, `close`, `top`, `stats`, and `merc msg` share one contract.

- `merc list` appends an `ENGINE` column and reports `running` while a detached turn is in flight, `open` when idle.
- `merc clear <name>` resets the recorded `thread_id` / `session_id` to `-` so the next `send` starts fresh.
- On `resume` without `--engine`, the recorded engine is reused.
- `merc tail <name> [-n N] [-f|--follow]` formats JSONL progress lines (`[thread]`, `[cmd+]`, `[cmd=0]`, `[tool+]`, `[msg]`, `[usage]`, `[error]`).

## Flexible flags & presets

On `open` and `resume`, `--engine`, `--controller`, `--dir`, `--preset`, and `--worktree` (`open` only) may appear in any order **before `--`**. Pass engine-specific flags after `--` (in PowerShell, quote `'--'`).

Presets live in `${MERC_CONFIG_DIR:-$HOME/.config/merc}/presets.json` (`%APPDATA%\merc\presets.json` on Windows); leading `~/` in preset args expands to `$HOME`:

```bash
merc preset set claude-dev --engine claude -- --permission-mode bypassPermissions
merc preset set codex-dev --engine codex -- -m gpt-6-luna --sandbox workspace-write --add-dir "$HOME/.local/state/merc"
merc preset list
merc preset show claude-dev
merc preset rm codex-dev
```

## Codex sandbox & `merc msg`

Under `--sandbox read-only`, Codex **cannot** append to `messages.jsonl` (`Operation not permitted`).

- Under `--sandbox workspace-write`, pass `--add-dir "$HOME/.local/state/merc"` (macOS/Linux) or `--add-dir "$env:LOCALAPPDATA\merc"` (Windows).
- On turn 2+ (`codex exec resume`), `merc` automatically translates `--sandbox` / `-s` → `-c sandbox_mode="..."` and `--add-dir` → `-c sandbox_workspace_write.writable_roots=[...]`, and strips unsupported `--color` and `--approve-for-me`.
- For explicitly authorized unattended runs, `--dangerously-bypass-approvals-and-sandbox` may be passed after `--`.

## Reserved flags

- **Codex:** `--json`, `-o` / `--output-last-message`, `-C` / `--cd`, `--ephemeral`.
- **Gemini:** `--output-format`, `-o`, `-p` / `--prompt`, `-r` / `--resume`.

## Transient error auto-retry

Detached engines auto-retry recognized transient network/5xx/timeout errors using `MERC_RETRY_DELAYS` (default `"30 60 120"`, max 3 retries; set `""` to disable). Auth, quota, permission, and invalid-request errors (`401`, `403`, `429`, `model_not_found`, `quota`, `operation not permitted`, etc.) fail immediately without retrying.

## Built-in git worktrees

- `merc --owner <id> open <name> --worktree <branch> --dir <repo>` creates an isolated worktree under `$state/worktrees/<name>` (override root with `MERC_WORKTREE_ROOT`), saves sidecar `worktree-<name>.json`, and rolls back if launch fails.
- `merc --owner <id> close <name> --cleanup-worktree` checks `git status --porcelain` first—if dirty, it refuses to close/delete; if clean, it removes the worktree and sidecar metadata.
- Closing without `--cleanup-worktree` keeps the worktree on disk and prints its path and branch.

## Multi-worker watch, dashboard, and stats

```bash
# Single blocking watch for all active (and newly opened) workers + board messages
merc --owner <id> msg watch --for lead --all [--since-now] [--timeout SEC]

# Zero-token terminal dashboard (interactive keys: q quit, r refresh, a reply latest ask)
merc --owner <id> top [--once] [--interval SEC] [--all-owners]

# Usage & latency aggregation across turns-*.jsonl
merc --owner <id> stats [--json] [--all-owners]
```

On `msg watch`, advance the message cursor from `messages[].seq` and each worker cursor separately from `events[].seq`. Timeouts exit with status `124`.

In **Antigravity**, launch `msg watch` via `run_command` with **`IsDaemon: true`, `WaitMsBeforeAsync: 500`** so user messages are not queued behind the watcher (it still auto-wakes the session when it exits). In **Claude Code**, use `run_in_background: true`.
