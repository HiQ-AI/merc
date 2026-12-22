# Merc

从另一个 Agent 或终端统一调度多个跨仓库、跨 worktree 的本地 Claude Code、Codex CLI 与 Gemini CLI 会话，提供共享消息板、终端实时看板与 Token/耗时统计。

[English](README.md)

[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE) [![CI](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml/badge.svg)](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml)

## 适用场景

- **跨仓库 / 多 worktree 并行开发。** 每个目标目录起一个具名会话，各自只加载本仓库的 `CLAUDE.md`、项目记忆和 hooks，不污染主控上下文。
- **外部或跨框架主控调度。** 当主控没有原生 `SendMessage` 时（例如 Codex、Cursor、Antigravity 或终端脚本），用 `merc send` / `wait` 派活收口，支持 Claude Code（默认）与 Codex CLI（`--engine codex`）双引擎；工作会话中途需要提问拍板时直接 `merc msg ask` 阻塞等答复（不必结束当前轮次），用 `merc msg post` 报进度，主控通过一条 `merc msg watch` 同时收中途消息和会话结束事件。
- **长任务不断线、可断点续跑。** 会话托管在 `tmux`（或 Windows Terminal）中，遇临时断连或 HTTP 5xx 自动重试，重启后用 `merc resume` 续接原对话。
- **同一台机器多个主控隔离。** 所有命令带 `--owner <controller-id>`，各主控只列出、通知和清理自己创建的会话。

**不需要用 Merc 的情况：** 单仓库的快速修改，或在单个 Claude Code 会话内就能完成的短时子任务（直接用原生子代理即可）。

## 主要功能

- 支持 `--engine claude|codex|gemini` 三引擎、可复用 `--preset` 启动预设与宽松参数顺序。
- 内置 `--worktree <branch>` / `close --cleanup-worktree` 隔离管理，并行开发无需手管 worktree。
- 提供 `merc tail` 实时进度、`merc stop` 中断当前轮保留上下文、瞬时错误自动重试、`msg watch --all` 一键盯全组、`merc top` 零 token 终端看板与 `merc stats` 成本统计。
- 提供本机级主控系统总线 `merc bus`（`register`、`peers`、`watch`、`post`/`ask`/`reply`），跨项目、跨宿主（Antigravity、Claude Code、Codex、Cursor）直连主控会话。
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

也可以保存启动预设，并在隔离的 git worktree 中启动 Codex CLI 会话（`workspace-write` 模式下附加 `--add-dir "$HOME/.local/state/merc"` 以允许写入 `messages.jsonl`；Windows 下使用 `--add-dir "$env:LOCALAPPDATA\merc"`）：

```sh
merc preset set codex-dev --engine codex -- --sandbox workspace-write --add-dir "$HOME/.local/state/merc"

# 宽松参数顺序：--preset/--controller/--worktree/--dir 可在 -- 前任意位置传递
merc --owner "$owner" open codex-a --preset codex-dev --controller lead --worktree feat/demo --dir /path/to/repo
merc --owner "$owner" send codex-a "Summarize README.md and ask before editing"

# 一键盯全组、实时看进度、中断当前轮、终端看板与 Token 统计
merc --owner "$owner" msg watch --for lead --all
merc --owner "$owner" tail codex-a -f
merc --owner "$owner" stop codex-a
merc --owner "$owner" top
merc --owner "$owner" stats

# 仅在 worktree 无未提交改动时自动清理
merc --owner "$owner" close codex-a --cleanup-worktree
```

同时支持 Gemini CLI（`--engine gemini`，底层调用 `gemini --output-format stream-json` / `--resume`）。分离引擎（`codex`、`gemini`）默认自动重试瞬时网络/5xx 错误（`MERC_RETRY_DELAYS`，默认 `"30 60 120"`），执行期间 `merc list` 的 `STATE` 为 `running`（`compact` 仅支持 Claude）。保留参数：Codex `--json`、`-o`/`--output-last-message`、`-C`/`--cd`、`--ephemeral`；Gemini `--output-format`、`-o`、`-p`/`--prompt`、`-r`/`--resume`。Windows 用户运行 `merc help`，详见[手册](docs/manual)。

## 主控间系统总线（`merc bus`）

`merc msg`（带 `--owner`）用于**主控 ↔ 自己小弟**的私域通讯；`merc bus`（不带 `--owner`）是本机级**主控 ↔ 主控**系统总线，存放在 `~/.local/state/merc/bus/`（Windows 为 `%LOCALAPPDATA%\merc\bus\`），零额外 LLM token 打通不同项目或不同宿主（例如 Antigravity 跨项目会话 ↔ Claude Code ↔ Codex ↔ Cursor）：

```sh
# 1. 各主控上线登记并挂后台监听（watch 在线时 peers 状态为 online）
merc bus register atuo --project /path/to/workspace --role "指挥官（平台与发版）" --host antigravity
merc bus watch --for atuo --after 0

# 2. 查看本机在线主控（跨框架版 ListAgents）
merc bus peers

# 3. 跨主控直连发消息（非阻塞 post，或阻塞 ask/reply）
merc bus post --from atuo --to relic-lead "请同步 #937 进展"
merc bus ask --from atuo --to relic-lead --timeout 300 "可以发版了吗？"
merc bus reply --from relic-lead --to-msg <msg_id> "已就绪"
```

## 设计取舍

- **不做小弟间自由对话的 Swarm**：工作会话只向所属主控汇报（`merc msg`）。小弟自由互聊容易乒乓死循环烧 token、私下改契约导致主控失控、排障时间线割裂；仅靠 `SKILL.md` 写“不要轻易使用”并不能可靠约束模型（一旦提供自由互聊入口，模型遇到复杂任务仍倾向把协作下放给小弟互聊）。跨项目协作应通过 `merc bus` 在主控层完成。
- **主控直调 CLI，不包 LLM 薄壳子代理**：在 `gemini-3.5-flash-lite` 上实测「只调 `merc`、原文透传」的薄壳子代理，单步固定携带 ~30.5K prompt/cache tokens（零试错单轮也要 ~275K–335K，实测通过组 550K、死循环组 2.32M）、增加 25s+ 调度延迟且出错时出现 20 次越界读源码。由主控直接调用 `merc` 为零转发开销。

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
