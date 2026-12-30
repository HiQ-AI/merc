---
name: merc
description: Manage local Claude Code CLI, Codex CLI and Gemini CLI workers with merc, or connect separate controller sessions across projects and hosts via the machine-wide merc bus (cross-project controller messaging, listing online controllers on this machine, register/peers/watch/post/ask/reply). Use whenever the user mentions merc, local terminal agents, open/resume/compact/clear/stop/close workers, or sending messages between controllers (e.g. Antigravity cross-project, Claude Code, Codex, Cursor). Not for Desktop session management, API agents, remote hosts, or changing global Claude/Codex/Gemini settings.
compatibility: macOS / Linux with tmux, jq and Bash, or Windows 11 with PowerShell 7.2+; installed merc v0.4+, Claude Code 2.1.332+ (default engine), Codex CLI (--engine codex), and/or Gemini CLI (--engine gemini).
---

# merc

Use the installed `merc` CLI (`merc.ps1` on Windows) directly from the controller. A skill teaches the workflow; it does not replace the executable, grant permissions, or justify a thin-shell LLM wrapper subagent.

## Two-tier messaging model

- **`merc msg` (requires `--owner <id>`):** private **controller ↔ its own workers** channel inside `~/.local/state/merc/owners/owner-<id>.state/`.
- **`merc bus` (NO `--owner`):** machine-wide **controller ↔ controller** system bus under `~/.local/state/merc/bus/` (`%LOCALAPPDATA%\merc\bus\` on Windows), bridging separate projects and hosts (Antigravity, Claude Code, Codex, Cursor) with zero extra LLM tokens.

## Progressive references (read only what you need)

| Task | Reference to read |
| --- | --- |
| Inside Claude Code (`ListAgents` / `SendMessage`), Claude tmux or Windows console, `StopFailure` hook, death watcher, reconciliation table, `clear` / `compact` / `resume` | [references/claude-native.md](references/claude-native.md) |
| Detached engines (`--engine codex` / `--engine gemini`), `--preset`, `--worktree`, Codex sandbox `--add-dir`, `tail` / `stop` / auto-retry, `msg watch --all`, `top` / `stats` | [references/detached-engines.md](references/detached-engines.md) |
| Cross-project / cross-host controller messaging (`merc bus register`, `peers`, `watch` wakeup loop, `post` / `ask` / `reply`) | [references/controller-bus.md](references/controller-bus.md) |

## Ownership & non-negotiables

1. **Verify the installed CLI first:** macOS `command -v merc && merc --help`; Windows resolve installed `merc.ps1` and run `help`. If `--owner` is missing, stop and report that `merc` must be updated.
2. **Which commands take `--owner <id>`:**
   - **Require `--owner <id>`:** `open`, `resume`, `send`, `read`, `tail`, `stop`, `wait`, `clear`, `compact`, `close`, `list`, `msg`, and owner-scoped `top` / `stats`.
   - **Global (do NOT pass `--owner`):** `bus` (rejects `--owner`), `preset`, `version`, `help`, `skill`, and `top --all-owners` / `stats --all-owners`.
3. **Stable controller ID:** choose one fresh ID per controlling conversation (reuse its session UUID if available, else `uuidgen` / `[guid]::NewGuid().ToString('D')`) and keep it across compaction/resume. Use globally distinct worker names (`<owner-frag>-<role>-<n>`, <=64 chars).
4. **Strict namespace hygiene:** an empty `merc --owner <id> list` means no workers for you—never inspect, adopt, or mutate foreign/legacy namespaces without explicit authorization. Owner IDs are non-secret grouping labels, not credentials.
5. **No global config tampering or secret leakage:** never read/copy credentials, edit `~/.claude/settings.json` or `~/.codex/config.toml`, auto-approve workspace trust, weaken PowerShell execution policy, or post secrets/tokens to plaintext `messages.jsonl`.
6. **Default & recommended engine is `claude`:** always prefer `--engine claude` (default, or `--preset claude-dev`) for local workers. In Antigravity / non-Claude-Code hosts, `claude` works seamlessly with `--preset claude-dev`, `--worktree`, `merc send`, `merc msg watch --all`, and `merc close --cleanup-worktree` (no Claude Code `ListAgents` required). Use `--engine codex` or `--engine gemini` only when explicitly requested by the user or when Claude hits quota/rate-limit/outage.
7. **Upgrade skills cleanly:** `merc skill install` preserves existing non-empty files; pass `--force` to refresh `SKILL.md` and `references/*.md` after upgrading `merc`.

## Quick cheatsheet

```bash
# Claude worker (default & recommended, tmux; supports --preset and --worktree)
merc preset set claude-dev --engine claude -- --permission-mode bypassPermissions
merc --owner <id> open <worker> --preset claude-dev --controller lead --worktree feat/task --dir /path/to/repo

# Codex worker (only on explicit request or when Claude hits quota/rate-limit/outage)
merc preset set codex-dev --engine codex -- --sandbox workspace-write --add-dir "$HOME/.local/state/merc"
merc --owner <id> open <worker> --preset codex-dev --controller lead --worktree feat/task --dir /path/to/repo

# Dispatch, watch whole owner namespace, inspect, interrupt, clean up
merc --owner <id> send <worker> "goal, evidence, scope"
merc --owner <id> msg watch --for lead --all
merc --owner <id> tail <worker> -f
merc --owner <id> stop <worker>        # interrupts detached turn, keeps session ID
merc --owner <id> top                  # zero-token live dashboard (q/r/a)
merc --owner <id> stats --json         # turns, errors, retries, tokens, duration
merc --owner <id> close <worker> --cleanup-worktree

# Controller-to-controller system bus (no --owner)
merc bus register <me> --project "$(pwd)" --role "<responsibility>" --host antigravity
merc bus peers
merc bus watch --for <me> --after 0 --timeout 0  # Antigravity: IsDaemon: true, WaitMsBeforeAsync: 500
merc bus post --from <me> --to <peer> "status update"
```

## Design trade-offs

- **No free-form worker Swarm:** keep worker traffic hub-and-spoke through its owning controller (`merc msg`). Unguarded worker-to-worker chat causes ping-pong loops, silent contract drift, and fragmented debugging; soft skill cautions ("use sparingly") do not reliably hold. Use `merc bus` strictly for controller-to-controller handoffs across projects.
- **No thin-shell LLM wrapper subagent:** call `merc` directly from the controller. Live benchmarking showed ~30.5K prompt/cache tokens per step (~275K–550K+ tokens per clean round-trip, 2.32M on a retry loop), +25s setup latency, and rule violations under retries.

## Report the result

Keep worker IDs, launch details, and routine polling internal unless requested. Distinguish dispatch from completion. Report material deliveries, major blockers, or decisions requiring the user. Never report another controller's idle workers as available capacity.
