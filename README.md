# <img src="assets/logo.svg" width="32" height="32" align="absmiddle" alt="Merc" /> Merc

Local multi-engine CLI worker pool (`Claude Code`, `Codex CLI`, `Gemini CLI`) and machine-wide controller-to-controller system bus (`merc bus`), with zero extra LLM wrapper tokens.

[简体中文](README.zh-CN.md)

[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE) [![CI](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml/badge.svg)](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml)

## Architecture at a Glance

Merc separates **private worker orchestration** from **cross-project controller coordination** using plain local JSONL files and atomic locks:

```text
  Controller A (Antigravity / Claude / Codex)        Controller B (any project / host)
        │           ▲                                       ▲           │
        │           └──────── merc bus (machine-wide) ──────┘           │
        │                        ~/.local/state/merc/bus/               │
        ▼                                                               ▼
  merc msg (--owner A)                                            merc msg (--owner B)
  ├─ worker-a (claude / tmux)                                     ├─ worker-b (codex)
  ├─ codex-a  (codex / worktree)                                  └─ gem-b    (gemini)
  └─ gem-a    (gemini)
```

- **`merc msg` (requires `--owner <id>`):** private **controller ↔ its own workers** channel under `~/.local/state/merc/owners/owner-<id>.state/`.
- **`merc bus` (no `--owner`):** machine-wide **controller ↔ controller** bus under `~/.local/state/merc/bus/` — a cross-project, cross-framework `ListAgents` + `SendMessage` layer without daemons or wrapper agents.

## When to Use

- **Parallel work across repos or worktrees.** Open one named worker per directory or `--worktree <branch>` so each session keeps its own project rules, memory, and hooks out of your main context.
- **Multi-engine orchestration from any host.** Drive `claude` (default), `codex`, or `gemini` workers from controllers that lack native `SendMessage` (Antigravity, Codex, Cursor, or terminal scripts). Workers report progress with `msg post` and ask questions mid-turn with `msg ask`.
- **Cross-project controller handoffs.** Connect separate Antigravity projects, Claude Code sessions, Codex CLI, or Cursor instances on the same machine via `merc bus`.
- **Long-running sessions with zero-token observability.** Transient disconnects and HTTP 5xx errors auto-retry; inspect all workers and pending questions in `merc tail`, `merc top`, and `merc stats`.

**When you don't need Merc:** single-repo quick edits, or short-lived subagents inside one Claude Code session.

## Install

macOS / Linux (`tmux`, `jq`, and `uuidgen` required for Claude/tmux):

```sh
curl -fsSL https://download.hiq.earth/cli/merc/latest/install.sh | sh
```

Windows 11 (PowerShell 7.2+):

```powershell
irm https://download.hiq.earth/cli/merc/latest/install.ps1 | iex
```

Fallback: [GitHub Releases](https://github.com/HiQ-AI/merc/releases/latest). Set `MERC_RELEASE_BASE_URL` to `https://github.com/HiQ-AI/merc/releases/latest/download` to download directly from GitHub.

Add `~/.local/bin` to `PATH` and run `merc version`. The installer places the skill (`SKILL.md` + `references/`) in `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/merc/`, preserving existing non-empty files. Run `merc skill install --force [directory]` to refresh after an upgrade.

## Core Workflows

### 1. Worker Pool (`--owner`)

Worker commands require `--owner <controller-id>` (a stable non-secret label per controlling conversation). On `open` / `resume`, `--engine`, `--controller`, `--dir`, `--preset`, and `--worktree` (`open` only) are accepted in any order before `--` (quote `'--'` in PowerShell).

**Quick Claude worker (default & recommended, tmux + preset + worktree):**

```sh
owner=$(uuidgen)

merc preset set claude-dev --engine claude -- --permission-mode bypassPermissions
merc --owner "$owner" open worker-a --preset claude-dev --controller lead --worktree feat/demo --dir /path/to/repo
merc --owner "$owner" send worker-a "Review PR #42 and report findings"
merc --owner "$owner" msg watch --for lead --all
merc --owner "$owner" read worker-a
merc --owner "$owner" close worker-a --cleanup-worktree
```

Attach visually at any time with `tmux -L merc attach -t worker-a` (`Ctrl-b` then `d` to detach).

**Preset + isolated git worktree + Codex worker:**

Under `--sandbox workspace-write`, pass `--add-dir "$HOME/.local/state/merc"` (Windows: `--add-dir "$env:LOCALAPPDATA\merc"`) so `merc msg` can append to `messages.jsonl`:

```sh
merc preset set codex-dev --engine codex -- --sandbox workspace-write --add-dir "$HOME/.local/state/merc"

merc --owner "$owner" open codex-a --preset codex-dev --controller lead --worktree feat/demo --dir /path/to/repo
merc --owner "$owner" send codex-a "Summarize README.md and ask before editing"

merc --owner "$owner" msg watch --for lead --all   # watch all active workers + board messages
merc --owner "$owner" tail codex-a -f              # stream formatted JSONL progress
merc --owner "$owner" stop codex-a                 # interrupt active turn, keep session ID
merc --owner "$owner" top                          # live dashboard (q quit, r refresh, a reply ask)
merc --owner "$owner" stats                        # turns, errors, retries, tokens, duration

merc --owner "$owner" close codex-a --cleanup-worktree   # removes only if working tree is clean
```

### 2. Controller Bus (`merc bus`)

Global commands (`bus`, `preset`, `skill`, `version`) do **not** take `--owner`. Register each controller session, run `watch` in the background (which flips its state to `online` while running and wakes the controller on arrival), and exchange cross-project handoffs directly:

```sh
# 1. Register and start listening (background task)
merc bus register lead-api --project /path/to/api --role "API service controller" --host antigravity
merc bus watch --for lead-api --after 0

# 2. Discover controllers on this machine (cross-framework ListAgents)
merc bus peers

# 3. Send non-blocking updates or blocking ask/reply
merc bus post --from lead-api --to lead-web "Schema v2 deployed to staging"
merc bus ask --from lead-api --to lead-web --timeout 300 "Ready to switch client?"
merc bus reply --from lead-web --to-msg <msg_id> "Ready"
```

After each wakeup, advance `--after` to the highest `messages[].seq` returned and re-hang `merc bus watch`. `merc top` also displays registered peers and unanswered bus `ask`s.

### 3. Engines at a Glance

| Engine | Execution | `compact` | `stop` | `merc msg` / sandbox notes | Reserved flags |
| --- | --- | --- | --- | --- | --- |
| `claude` (default) | Interactive `tmux` (Windows: hidden console) | Supported | Sends `Escape` + `C-c` | Session-only `Stop` + `StopFailure` hooks | `-n`/`--name`, `-p`/`--print`, `--bg`/`--background`, `-r`/`-c`/`--resume`/`--continue`/`--session-id`/`--fork-session`, `--settings` |
| `codex` | Detached `codex exec --json` / `exec resume` | Rejected | Kills turn PID, keeps `thread_id` | Under `workspace-write`, add `--add-dir "$HOME/.local/state/merc"`; translated automatically on resume | `--json`, `-o`/`--output-last-message`, `-C`/`--cd`, `--ephemeral` |
| `gemini` | Detached `gemini --output-format stream-json` / `--resume` | Rejected | Kills turn PID, keeps `session_id` | Shares `turn-<name>.json` and `turns-<name>.jsonl` | `--output-format`, `-o`, `-p`/`--prompt`, `-r`/`--resume` |

Detached engines (`codex`, `gemini`) report `running` in `merc list` while a turn is in flight and auto-retry transient network/5xx/timeout errors (`MERC_RETRY_DELAYS`, default `"30 60 120"`; set `""` to disable). On Windows, run `merc help` and see the [manual](docs/manual).

## Design Trade-offs

- **Hub-and-Spoke + Controller Bus instead of free-form worker Swarm.** Workers report only to their owning controller (`merc msg`). Free-form worker-to-worker chat causes ping-pong token burn, silent contract drift, and fragmented debugging—and soft skill warnings ("use sparingly") do not reliably constrain agents once a free-form channel exists. Cross-project coordination belongs between controllers on `merc bus`.
- **Direct CLI instead of thin-shell LLM wrapper subagents.** Live benchmarking with a lightweight wrapper model (`flash_lite`) showed ~30.5K prompt/cache tokens per step (~275K–550K+ tokens per clean round-trip, 2.32M on a retry loop), +25s latency overhead, and rule violations under retries. Calling `merc` directly incurs zero wrapper token overhead.

## Use with AI Agents

Give controllers the progressive [Merc skill](skills/merc/SKILL.md) (6 KB entry point). Agents load only the reference matching their task:

- [claude-native.md](skills/merc/references/claude-native.md) — `ListAgents` / `SendMessage`, tmux & Windows console lifecycle, death watcher, reconciliation table, `clear` / `compact` / `resume`.
- [detached-engines.md](skills/merc/references/detached-engines.md) — `codex` / `gemini` contracts, presets, worktrees, sandbox `--add-dir`, auto-retry, `tail` / `stop` / `top` / `stats`.
- [controller-bus.md](skills/merc/references/controller-bus.md) — `merc bus` contract, wakeup loop, unregister policy, `top` integration.

## HiQ Tool Suite

Standalone tools linked by the [Command Contract v1](https://github.com/HiQ-AI/cortex-cli/blob/main/command-contract-v1.md). Each tool can be installed and used independently.

| Tool | Role | Account |
| --- | --- | --- |
| [Fixer](https://github.com/HiQ-AI/fixer) | Shared task ledger and handoffs for people and AI agents | Self-hosted |
| **[Merc](https://github.com/HiQ-AI/merc)** | Local multi-engine CLI worker pool and controller bus | Local only |
| [Comms](https://github.com/HiQ-AI/comms) | Resident IM watcher daemon and CLI for AI agents | Local only (`dws`) |
| [Cortex CLI](https://github.com/HiQ-AI/cortex-cli) | Manifest-driven installer, upgrader and identity doctor | Local only |
| [Tinker](https://github.com/HiQ-AI/tinker) | LCA dataset editor CLI and stdio MCP client | HiQ Editor account |
| [Environmental Data](https://github.com/HiQ-AI/environmental-data) | Traceable LCA background data and published EPD search CLI | HiQ account (EPDs public) |

Full overview and architecture: [github.com/HiQ-AI](https://github.com/HiQ-AI)

## Security & License

Merc stores state and messages locally under `~/.local/state/merc` (`owners/` and `bus/`) on macOS/Linux or `%LOCALAPPDATA%\merc` on Windows (`0700` dirs, `0600` files). Owner IDs group records; they are not credentials. Merc does not copy Claude, Codex, or Gemini credentials or modify global settings. [Apache-2.0](LICENSE).

Merc was previously called `cc-pool`.
