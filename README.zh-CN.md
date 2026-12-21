# Merc

从另一个 Agent 或终端统一调度多个跨仓库、跨 worktree 的本地 Claude Code 与 Codex CLI 会话，并通过共享消息板收发进度与中途拍板。

[English](README.md)

[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE) [![CI](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml/badge.svg)](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml)

## 适用场景

- **跨仓库 / 多 worktree 并行开发。** 每个目标目录起一个具名会话，各自只加载本仓库的 `CLAUDE.md`、项目记忆和 hooks，不污染主控上下文。
- **外部或跨框架主控调度。** 当主控没有原生 `SendMessage` 时（例如 Codex、Cursor、Antigravity 或终端脚本），用 `merc send` / `wait` 派活收口，支持 Claude Code（默认）与 Codex CLI（`--engine codex`）双引擎；工作会话中途需要提问拍板时直接 `merc msg ask` 阻塞等答复（不必结束当前轮次），用 `merc msg post` 报进度，主控通过一条 `merc msg watch` 同时收中途消息和会话结束事件。
- **长任务不断线、可断点续跑。** 会话托管在 `tmux`（或 Windows Terminal）中，遇临时断连或 HTTP 5xx 自动重试，重启后用 `merc resume` 续接原对话。
- **同一台机器多个主控隔离。** 所有命令带 `--owner <controller-id>`，各主控只列出、通知和清理自己创建的会话。

**不需要用 Merc 的情况：** 单仓库的快速修改，或在单个 Claude Code 会话内就能完成的短时子任务（直接用原生子代理即可）。

## 主要功能

- 在可信项目中启动具名 Claude Code 或 Codex CLI 会话（`--engine claude|codex`），重启后可继续原来的对话。
- 按主控分组，各主控只列出和管理自己的会话。
- 在本地共享消息板上同步进度、提问和等待回复。

## 快速开始

macOS / Linux:

```sh
curl -fsSL https://download.hiq.earth/cli/merc/latest/install.sh | sh
```

Windows 11 (PowerShell 7.2+):

```powershell
irm https://download.hiq.earth/cli/merc/latest/install.ps1 | iex
```

备用下载：[GitHub Releases](https://github.com/HiQ-AI/merc/releases/latest)。将 `MERC_RELEASE_BASE_URL` 设为 `https://github.com/HiQ-AI/merc/releases/latest/download` 可从 GitHub 下载安装包。

将 `~/.local/bin` 加入 `PATH`，运行 `merc version`。安装器会将技能写入 `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/merc/`，保留已有非空 `SKILL.md`。用 `merc skill install [目录]` 安装到指定目录。

在 macOS / Linux 上，准备好 `tmux`、`jq` 和 `uuidgen`，登录 Claude Code 2.1.332 或更高版本，确保目标目录已被 Claude Code 信任，然后跑通一次完整调度：

```sh
owner=$(uuidgen)

# 1. 在目标仓库启动具名会话，并绑定当前主控
merc --owner "$owner" --controller lead open worker-a /path/to/repo

# 2. 确认会话就绪后派发任务
merc --owner "$owner" send worker-a "Review PR #42 and report findings"

# 3. 统一等待中途提问/进度或会话停机终态
merc --owner "$owner" msg watch --for lead --after 0 --worker worker-a:0
# （若只等该会话结束：merc --owner "$owner" wait worker-a）

# 4. 读取输出；确认空闲且任务完成后关闭
merc --owner "$owner" read worker-a
merc --owner "$owner" list
merc --owner "$owner" close worker-a
```

需要随时切进终端查看时，执行 `tmux -L merc attach -t worker-a`。

也可以在同一个 owner 命名空间和消息板上启动 Codex CLI 会话（`workspace-write` 模式下需附加 `--add-dir "$HOME/.local/state/merc"` 以允许写入 `messages.jsonl`；Windows 下使用 `--add-dir "$env:LOCALAPPDATA\merc"`）：

```sh
merc --owner "$owner" --controller lead open --engine codex codex-a /path/to/repo -- \
  --sandbox workspace-write --add-dir "$HOME/.local/state/merc"
merc --owner "$owner" send codex-a "Summarize README.md and ask before editing"
merc --owner "$owner" msg watch --for lead --after 0 --worker codex-a:0
```

Codex 会话以分离轮次方式运行 `codex exec --json` / `codex exec resume --json`，执行期间 `merc list` 的 `STATE` 为 `running`（`compact` 仅支持 Claude）。保留参数：`--json`、`-o`/`--output-last-message`、`-C`/`--cd`、`--ephemeral`。Windows 用户运行 `merc help`，详见[手册](docs/manual)。

## 与 AI Agent 配合使用

让主控加载 [Merc 技能](skills/merc/SKILL.md)，同一任务始终使用同一个 owner ID。分派任务前先确认会话已就绪，`list` 只显示会话记录，无法判断 Claude 是否在等待输入。

## HiQ 工具套件

各工具独立安装、独立使用，通过[命令约定 v1](https://github.com/HiQ-AI/cortex-cli/blob/main/command-contract-v1.md) 协同工作。

| 工具 | 定位 | 账号要求 |
| --- | --- | --- |
| [Fixer](https://github.com/HiQ-AI/fixer) | 人与 AI Agent 共用的任务账本与交接流 | 自部署 |
| **[Merc](https://github.com/HiQ-AI/merc)** | 本机多终端会话池与共享消息板 | 纯本机 |
| [Comms](https://github.com/HiQ-AI/comms) | 常驻 IM 消息守望守护进程与 CLI | 纯本机（需 `dws`） |
| [Cortex CLI](https://github.com/HiQ-AI/cortex-cli) | 按清单安装、升级与自检各工具的管家入口 | 纯本机 |
| [Tinker](https://github.com/HiQ-AI/tinker) | LCA 数据集编辑器 CLI 与 stdio MCP 客户端 | 需 HiQ Editor 账号 |
| [Environmental Data](https://github.com/HiQ-AI/environmental-data) | 可溯源 LCA 背景库与已发布 EPD 检索 CLI | 需 HiQ 账号（EPD 公开） |

完整生态与协作架构见 [github.com/HiQ-AI](https://github.com/HiQ-AI)。

## 安全与许可

会话记录和消息保存在本机，macOS 默认位置为 `~/.local/state/merc`，Windows 为 `%LOCALAPPDATA%\merc`。owner ID 用于分组，不是凭据。Merc 不复制 Claude 或 Codex 凭据，也不修改全局设置。采用 [Apache-2.0](LICENSE) 许可。

Merc 原名 `cc-pool`。
