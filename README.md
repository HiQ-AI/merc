# Merc

Orchestrate long-lived local Claude Code, Codex CLI and Gemini CLI workers across repositories and worktrees from another agent or terminal, with a shared message board, terminal dashboard, and usage stats.

[简体中文](README.zh-CN.md)

[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE) [![CI](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml/badge.svg)](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml)

## When to Use

- **Parallel work across repos or worktrees.** Open one named worker per directory so each session loads its own `CLAUDE.md`, project memory, and hooks without mixing context into your main conversation.
- **External or cross-framework orchestration.** Drive local Claude Code (default) or Codex CLI (`--engine codex`) workers from controllers that lack native `SendMessage` (such as Codex, Cursor, Antigravity, or a terminal script). Workers report progress with `merc msg post`, ask for decisions mid-turn with `merc msg ask` without ending their turn, and you receive both messages and worker stops in one `merc msg watch`.
- **Long-running sessions that survive disconnects.** Workers live in `tmux` (or Windows Terminal). Transient disconnects and HTTP 5xx responses trigger session-level retries, and `merc resume` picks up the same conversation after a restart.
- **Multiple controllers on one machine.** Pass `--owner <controller-id>` so each controller lists, messages, and cleans up only its own workers.

**When you don't need Merc:** single-repo quick edits, or short-lived subagents running inside one Claude Code session.

## Highlights

- Start named Claude Code, Codex CLI, or Gemini CLI workers (`--engine claude|codex|gemini`) with reusable `--preset` profiles and flexible flag ordering.
- Isolate parallel tasks with built-in `--worktree <branch>` / `close --cleanup-worktree` management.
- Monitor progress with `merc tail`, interrupt turns safely with `merc stop`, auto-retry transient failures, watch all workers with `msg watch --all`, inspect the live `merc top` dashboard, and track cost/latency with `merc stats`.
- Connect controllers across separate projects and frameworks (Antigravity, Claude Code, Codex, Cursor) via the machine-wide `merc bus` system bus (`register`, `peers`, `watch`, `post`/`ask`/`reply`).
- Group workers by controller so each controller lists and manages its own sessions.
- Post updates, ask questions and wait for replies on a shared local message board.

## Quick Start

macOS / Linux:

```sh
curl -fsSL https://download.hiq.earth/cli/merc/latest/install.sh | sh
```

Windows 11 (PowerShell 7.2+):

```powershell
irm https://download.hiq.earth/cli/merc/latest/install.ps1 | iex
```

Fallback: [GitHub Releases](https://github.com/HiQ-AI/merc/releases/latest). Set `MERC_RELEASE_BASE_URL` to `https://github.com/HiQ-AI/merc/releases/latest/download` to download packages from GitHub.

Add `~/.local/bin` to `PATH` and run `merc version`. The installer puts the skill in `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/merc/` and preserves any nonempty `SKILL.md`. Use `merc skill install [directory]` to choose another destination.

On macOS / Linux, install `tmux`, `jq` and `uuidgen`, sign in to Claude Code 2.1.332 or later, then run a full controller flow (make sure the target directory is already trusted by Claude Code):

```sh
owner=$(uuidgen)

# 1. Start a named worker bound to this controller
merc --owner "$owner" --controller lead open worker-a /path/to/repo

# 2. Send a task once the worker is ready for input
merc --owner "$owner" send worker-a "Review PR #42 and report findings"

# 3. Wait for mid-turn messages/questions or worker completion
merc --owner "$owner" msg watch --for lead --after 0 --worker worker-a:0
# (or wait only for this worker to stop: merc --owner "$owner" wait worker-a)

# 4. Inspect output and list/close when finished and idle
merc --owner "$owner" read worker-a
merc --owner "$owner" list
merc --owner "$owner" close worker-a
```

Attach visually at any time with `tmux -L merc attach -t worker-a`.

Save a reusable preset and run a Codex CLI worker in an isolated git worktree (add `--add-dir "$HOME/.local/state/merc"` under `workspace-write` so `merc msg` can append to `messages.jsonl`; on Windows use `--add-dir "$env:LOCALAPPDATA\merc"`):

```sh
merc preset set codex-dev --engine codex -- --sandbox workspace-write --add-dir "$HOME/.local/state/merc"

# Flexible flags: --preset/--controller/--worktree/--dir work in any order before --
merc --owner "$owner" open codex-a --preset codex-dev --controller lead --worktree feat/demo --dir /path/to/repo
merc --owner "$owner" send codex-a "Summarize README.md and ask before editing"

# Watch the whole owner namespace, stream live progress, interrupt, or inspect dashboard & stats
merc --owner "$owner" msg watch --for lead --all
merc --owner "$owner" tail codex-a -f
merc --owner "$owner" stop codex-a
merc --owner "$owner" top
merc --owner "$owner" stats

# Clean up only if the worktree has no uncommitted changes
merc --owner "$owner" close codex-a --cleanup-worktree
```

Gemini CLI is also supported via `--engine gemini` (`gemini --output-format stream-json` / `--resume`). Detached engines (`codex`, `gemini`) auto-retry transient network/5xx errors (`MERC_RETRY_DELAYS`, default `"30 60 120"`), report `running` in `merc list`, and reject `compact` (Claude-only). Reserved flags: Codex `--json`, `-o`/`--output-last-message`, `-C`/`--cd`, `--ephemeral`; Gemini `--output-format`, `-o`, `-p`/`--prompt`, `-r`/`--resume`. On Windows, start with `merc help`. See the [manual](docs/manual).

## Controller-to-Controller Bus (`merc bus`)

Use `merc msg` (with `--owner`) for **private controller ↔ worker** messages. Use `merc bus` (no `--owner`) as a **machine-wide controller ↔ controller** system bus under `~/.local/state/merc/bus/` (`%LOCALAPPDATA%\merc\bus\` on Windows), bridging separate projects or agent hosts (Antigravity cross-project sessions, Claude Code, Codex, Cursor) with zero extra LLM tokens:

```sh
# 1. Register each controller session and start a background listener
merc bus register atuo --project /path/to/workspace --role "Platform commander" --host antigravity
merc bus watch --for atuo --after 0

# 2. Discover active controllers (cross-framework ListAgents)
merc bus peers

# 3. Message another controller directly (non-blocking post, or blocking ask/reply)
merc bus post --from atuo --to relic-lead "Check status of #937"
merc bus ask --from atuo --to relic-lead --timeout 300 "Ready to release?"
merc bus reply --from relic-lead --to-msg <msg_id> "Green to release"
```

## Design Trade-offs

- **No free-form worker-to-worker Swarm:** Workers report only to their owning controller (`merc msg`). Unguarded peer-to-peer chat between workers leads to ping-pong token burn, silent contract drift, and fragmented debugging—and soft skill-level warnings ("use sparingly") do not reliably prevent agents from chatting once a free-form channel is exposed. Cross-project coordination belongs on `merc bus` between controllers.
- **Direct CLI calls over thin-shell LLM subagent wrappers:** Live benchmarking with a lightweight wrapper model (`flash_lite`) showed ~30.5K prompt/cache tokens per step (~275K–550K+ tokens per clean round-trip, 2.3M on a retry loop), +25s setup latency, and rule violations under retries. Calling `merc` directly from the controller incurs zero wrapper token overhead.

## Use with AI Agents

Give the controller the [Merc skill](skills/merc/SKILL.md). Keep the same owner ID for the task. Check that the worker is ready before sending an assignment: `list` shows session records, not whether Claude is waiting for input.

## HiQ Tool Suite

Standalone tools linked by the [Command Contract v1](https://github.com/HiQ-AI/cortex-cli/blob/main/command-contract-v1.md). Each tool can be installed and used independently.

| Tool | Role | Account |
| --- | --- | --- |
| [Fixer](https://github.com/HiQ-AI/fixer) | Shared task ledger and handoffs for people and AI agents | Self-hosted |
| **[Merc](https://github.com/HiQ-AI/merc)** | Local multi-worker CLI session pool and message board | Local only |
| [Comms](https://github.com/HiQ-AI/comms) | Resident IM watcher daemon and CLI for AI agents | Local only (`dws`) |
| [Cortex CLI](https://github.com/HiQ-AI/cortex-cli) | Manifest-driven installer, upgrader and identity doctor | Local only |
| [Tinker](https://github.com/HiQ-AI/tinker) | LCA dataset editor CLI and stdio MCP client | HiQ Editor account |
| [Environmental Data](https://github.com/HiQ-AI/environmental-data) | Traceable LCA background data and published EPD search CLI | HiQ account (EPDs public) |

Full overview and architecture: [github.com/HiQ-AI](https://github.com/HiQ-AI)

## Security & License

Merc stores session records and messages under `~/.local/state/merc` on macOS or `%LOCALAPPDATA%\merc` on Windows. Owner IDs group records; they are not credentials. Merc does not copy Claude or Codex credentials or change global settings. [Apache-2.0](LICENSE).

Merc was previously called `cc-pool`.
