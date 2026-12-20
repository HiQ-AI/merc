# Merc

Run several local Claude Code sessions side by side and exchange messages without switching terminals.

[简体中文](README.zh-CN.md)

[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE) [![CI](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml/badge.svg)](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml)

## Highlights

- Start a named worker in a trusted project and resume its conversation after a restart.
- Group workers by controller so each controller lists and manages its own sessions.
- Post updates, ask questions and wait for replies on a shared local message board.

## Quick Start

Merc runs locally. On macOS, sign in to Claude Code 2.1.332 or later and install `tmux` and `jq` (`brew install tmux jq`). From a trusted project directory, start a reviewer:

```sh
git clone https://github.com/HiQ-AI/merc.git
owner=$(uuidgen)
./merc/merc --owner "$owner" open "review-$owner" .
./merc/merc --owner "$owner" list
```

Attach with `tmux -L merc attach -t "review-$owner"`. When the worker is idle and finished, run `./merc/merc --owner "$owner" close "review-$owner"`. On Windows, start with `pwsh -File .\merc.ps1 help` from the clone. See the [manual](docs/manual).

## Use with AI Agents

Give the controller the [Merc skill](skills/merc/SKILL.md). Keep the same owner ID for the task. Check that the worker is ready before sending an assignment: `list` shows session records, not whether Claude is waiting for input.

## HiQ Tool Suite

Standalone tools linked by the [Command Contract v1](https://github.com/HiQ-AI/cortex-cli/blob/main/command-contract-v1.md). Each tool can be installed and used independently.

| Tool | Role | Account |
| --- | --- | --- |
| [Fixer](https://github.com/HiQ-AI/fixer) | Shared task ledger and handoffs for people and AI agents | Self-hosted |
| **[Merc](https://github.com/HiQ-AI/merc)** | Local multi-worker CLI session pool and message board | Local only |
| [Comms](https://github.com/HiQ-AI/comms) | Resident IM watcher daemon and CLI for AI agents | Local only (`dws`) |
| [Handler](https://github.com/HiQ-AI/handler) | Read-only database query, temp grants and change approvals | Self-hosted |
| [Cortex CLI](https://github.com/HiQ-AI/cortex-cli) | Manifest-driven installer, upgrader and identity doctor | Local only |
| [Tinker](https://github.com/HiQ-AI/tinker) | LCA dataset editor CLI and stdio MCP client | HiQ Editor account |
| [Environmental Data](https://github.com/HiQ-AI/environmental-data) | Traceable LCA background data and published EPD search CLI | HiQ account (EPDs public) |

Full overview and architecture: [github.com/HiQ-AI](https://github.com/HiQ-AI)

## Security & License

Merc stores session records and messages under `~/.local/state/merc` on macOS or `%LOCALAPPDATA%\merc` on Windows. Owner IDs group records; they are not credentials. Merc does not copy Claude credentials or change global settings. [Apache-2.0](LICENSE).

Merc was previously called `cc-pool`.
