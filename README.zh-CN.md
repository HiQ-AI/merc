# <img src="assets/logo.svg" width="32" height="32" align="absmiddle" alt="Merc" /> Merc

本机多引擎 CLI 会话池（`Claude Code`、`Codex CLI`、`Gemini CLI`）与跨项目主控系统总线（`merc bus`），零额外 LLM 转发开销。

[English](README.md)

[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE) [![CI](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml/badge.svg)](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml)

## 整体架构

Merc 用纯本机 JSONL 文件和原子锁，把**主控管自己小弟的私域调度**和**跨项目主控间的系统通讯**清晰拆成两层：

```text
  主控 A（Antigravity / Claude / Codex）             主控 B（另一项目 / 另一宿主）
        │           ▲                                       ▲           │
        │           └──────── merc bus（本机全局总线）────────┘           │
        │                        ~/.local/state/merc/bus/               │
        ▼                                                               ▼
  merc msg（--owner A）                                           merc msg（--owner B）
  ├─ worker-a（claude / tmux）                                    ├─ worker-b（codex）
  ├─ codex-a （codex / worktree）                                 └─ gem-b   （gemini）
  └─ gem-a   （gemini）
```

- **`merc msg`（必须带 `--owner <id>`）：** **主控 ↔ 自己小弟**的私域通道，隔离在 `~/.local/state/merc/owners/owner-<id>.state/`。
- **`merc bus`（不带 `--owner`）：** 本机级**主控 ↔ 主控**系统总线，位于 `~/.local/state/merc/bus/`——无需常驻 daemon 或 LLM 薄壳代理，即实现跨项目、跨框架版 `ListAgents` + `SendMessage`。

## 适用场景

- **跨仓库 / 多 worktree 并行开发。** 按目录或 `--worktree <branch>` 起具名会话，各自加载独立的项目规则、记忆和 hooks，不污染主控上下文。
- **跨框架调度三引擎。** 当主控没有原生 `SendMessage`（如 Antigravity、Codex、Cursor 或终端脚本）时，统一驱动 `claude`（默认）、`codex`、`gemini` 会话；工作会话用 `msg post` 报进度、用 `msg ask` 中途提问等拍板。
- **跨项目 / 跨宿主主控直连。** 通过 `merc bus` 打通本机上相互隔离的 Antigravity 跨项目会话、Claude Code、Codex CLI 与 Cursor。
- **长任务自愈与零 token 可观测。** 瞬时断连和 HTTP 5xx 自动重试；通过 `merc tail`、`merc top`、`merc stats` 实时看进度、回问题、算 Token 与耗时。

**不需要用 Merc 的情况：** 单仓库快速修改，或在单个 Claude Code 会话内就能完成的短时子任务。

## 安装

macOS / Linux（Claude/tmux 引擎需 `tmux`、`jq`、`uuidgen`）：

```sh
curl -fsSL https://download.hiq.earth/cli/merc/latest/install.sh | sh
```

Windows 11（PowerShell 7.2+）：

```powershell
irm https://download.hiq.earth/cli/merc/latest/install.ps1 | iex
```

备用下载：[GitHub Releases](https://github.com/HiQ-AI/merc/releases/latest)。将 `MERC_RELEASE_BASE_URL` 设为 `https://github.com/HiQ-AI/merc/releases/latest/download` 可直接从 GitHub 拉取安装包。

将 `~/.local/bin` 加入 `PATH`，运行 `merc version`。安装器会将完整技能（`SKILL.md` + `references/`）写入 `${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/merc/`，并保留已有非空文件；升级后执行 `merc skill install --force [目录]` 可强制刷新到最新版。

## 核心用法

### 1. 会话池调度（`--owner`）

管理小弟的命令需要带 `--owner <controller-id>`（每个主控会话固定一个非秘密标识）。`open` / `resume` 在 `--` 之前支持任意顺序传递 `--engine`、`--controller`、`--dir`、`--preset`、`--worktree`（仅 `open`）；PowerShell 下请写 `'--'`。

**快速起 Claude 会话（默认推荐，tmux + 预设 + 隔离 worktree）：**

```sh
owner=$(uuidgen)

merc preset set claude-dev --engine claude -- --permission-mode bypassPermissions
merc --owner "$owner" open worker-a --preset claude-dev --controller lead --worktree feat/demo --dir /path/to/repo
merc --owner "$owner" send worker-a "Review PR #42 and report findings"
merc --owner "$owner" msg watch --for lead --all
merc --owner "$owner" read worker-a
merc --owner "$owner" close worker-a --cleanup-worktree
```

随时执行 `tmux -L merc attach -t worker-a` 切进终端查看（`Ctrl-b` 再按 `d` 脱离）。

**预设 + 隔离 worktree + Codex 会话：**

`workspace-write` 模式下附加 `--add-dir "$HOME/.local/state/merc"`（Windows 为 `--add-dir "$env:LOCALAPPDATA\merc"`），让工作会话能写入 `messages.jsonl`：

```sh
merc preset set codex-dev --engine codex -- --sandbox workspace-write --add-dir "$HOME/.local/state/merc"

merc --owner "$owner" open codex-a --preset codex-dev --controller lead --worktree feat/demo --dir /path/to/repo
merc --owner "$owner" send codex-a "Summarize README.md and ask before editing"

merc --owner "$owner" msg watch --for lead --all   # 一键盯全组终态 + 中途消息
merc --owner "$owner" tail codex-a -f              # 流式查看格式化 JSONL 进度
merc --owner "$owner" stop codex-a                 # 中断当前轮，保留 session ID
merc --owner "$owner" top                          # 零 token 终端看板（q 退出 / r 刷新 / a 回复）
merc --owner "$owner" stats                        # 汇总轮次、错误、重试、Token 与耗时

merc --owner "$owner" close codex-a --cleanup-worktree   # 仅在工作区干净时清理 worktree
```

### 2. 主控间系统总线（`merc bus`）

全局命令（`bus`、`preset`、`skill`、`version`）**不带 `--owner`**。各主控上线登记后挂一条后台 `watch`（运行期间自动显示 `online`，收到消息立刻退出唤醒主控），即可跨项目直连：

```sh
# 1. 上线登记并挂后台监听
merc bus register lead-api --project /path/to/api --role "API 服务主控" --host antigravity
merc bus watch --for lead-api --after 0

# 2. 查看本机在线主控（跨框架版 ListAgents）
merc bus peers

# 3. 跨主控发消息（非阻塞 post，或阻塞 ask/reply）
merc bus post --from lead-api --to lead-web "Schema v2 已上测试环境"
merc bus ask --from lead-api --to lead-web --timeout 300 "客户端可以切了吗？"
merc bus reply --from lead-web --to-msg <msg_id> "已就绪"
```

每次唤醒处理完后，把 `--after` 推进到返回的最新 `messages[].seq` 并立即续挂下一次 `merc bus watch`。`merc top` 也会同时展示在线主控与未回复的跨主控 `ask`。

### 3. 三引擎对比

| 引擎 | 运行形态 | `compact` | `stop` | `merc msg` / 沙箱说明 | 保留参数 |
| --- | --- | --- | --- | --- | --- |
| `claude`（默认） | 交互式 `tmux`（Windows：隐藏控制台） | 支持 | 发 `Escape` + `C-c` | 会话级 `Stop` + `StopFailure` 重试 hooks | `-n`/`--name`、`-p`/`--print`、`--bg`/`--background`、`-r`/`-c`/`--resume`/`--continue`/`--session-id`/`--fork-session`、`--settings` |
| `codex` | 分离 `codex exec --json` / `exec resume` | 不支持 | 杀当前轮 PID，保留 `thread_id` | `workspace-write` 下加 `--add-dir "$HOME/.local/state/merc"`；续聊自动转译 `-c` 参数 | `--json`、`-o`/`--output-last-message`、`-C`/`--cd`、`--ephemeral` |
| `gemini` | 分离 `gemini --output-format stream-json` / `--resume` | 不支持 | 杀当前轮 PID，保留 `session_id` | 共用 `turn-<name>.json` 与 `turns-<name>.jsonl` | `--output-format`、`-o`、`-p`/`--prompt`、`-r`/`--resume` |

分离引擎（`codex`、`gemini`）执行中在 `merc list` 显示 `running`，遇瞬时网络/5xx/超时自动退避重试（`MERC_RETRY_DELAYS`，默认 `"30 60 120"`，设为 `""` 关闭）。Windows 用户运行 `merc help`，详见[手册](docs/manual)。

## 设计取舍

- **主从调度 + 主控总线，不做小弟自由互聊的 Swarm。** 工作会话只向所属主控汇报（`merc msg`）。小弟自由互聊容易乒乓死循环烧 token、私下改契约失控、排障时间线割裂；仅靠 `SKILL.md` 写“不要轻易使用”约束不住模型（一旦暴露自由互聊入口，模型遇到复杂任务仍倾向把协作甩给小弟互聊）。跨项目协作统一走 `merc bus` 在主控层完成。
- **主控直调 CLI，不包 LLM 薄壳子代理。** 在 `gemini-3.5-flash-lite` 上实测「只调 `merc`、原文透传」的薄壳子代理，单步固定携带 ~30.5K prompt/cache tokens（零试错单轮也要 ~275K–335K，实测通过组 550K、死循环组 2.32M），增加 25s+ 调度延迟且出错时出现 20 次越界读源码。由主控直接调用 `merc` 为零转发开销。

## 与 AI Agent 配合使用

让主控加载渐进式 [Merc 技能](skills/merc/SKILL.md)（主入口仅 6 KB），按任务按需读取对应参考：

- [claude-native.md](skills/merc/references/claude-native.md) — `ListAgents` / `SendMessage`、tmux 与 Windows 控制台、死活巡检、状态对账表、`clear` / `compact` / `resume`。
- [detached-engines.md](skills/merc/references/detached-engines.md) — `codex` / `gemini` 契约、预设、worktree、沙箱 `--add-dir`、自动重试、`tail` / `stop` / `top` / `stats`。
- [controller-bus.md](skills/merc/references/controller-bus.md) — `merc bus` 契约、唤醒续挂循环、注销策略、`top` 展示。

## HiQ 工具套件

各工具独立安装、独立使用，通过[命令约定 v1](https://github.com/HiQ-AI/cortex-cli/blob/main/command-contract-v1.md) 协同工作。

| 工具 | 定位 | 账号要求 |
| --- | --- | --- |
| [Fixer](https://github.com/HiQ-AI/fixer) | 人与 AI Agent 共用的任务账本与交接流 | 自部署 |
| **[Merc](https://github.com/HiQ-AI/merc)** | 本机多引擎 CLI 会话池与主控系统总线 | 纯本机 |
| [Comms](https://github.com/HiQ-AI/comms) | 常驻 IM 消息守望守护进程与 CLI | 纯本机（需 `dws`） |
| [Cortex CLI](https://github.com/HiQ-AI/cortex-cli) | 按清单安装、升级与自检各工具的管家入口 | 纯本机 |
| [Tinker](https://github.com/HiQ-AI/tinker) | LCA 数据集编辑器 CLI 与 stdio MCP 客户端 | 需 HiQ Editor 账号 |
| [Environmental Data](https://github.com/HiQ-AI/environmental-data) | 可溯源 LCA 背景库与已发布 EPD 检索 CLI | 需 HiQ 账号（EPD 公开） |

完整生态与协作架构见 [github.com/HiQ-AI](https://github.com/HiQ-AI)。

## 安全与许可

会话记录和消息保存在本机，macOS/Linux 默认位于 `~/.local/state/merc`（`owners/` 与 `bus/`），Windows 为 `%LOCALAPPDATA%\merc`（目录 `0700`、文件 `0600`）。owner ID 仅用于分组，不是凭据。Merc 不复制 Claude、Codex 或 Gemini 凭据，也不修改全局设置。采用 [Apache-2.0](LICENSE) 许可。

Merc 原名 `cc-pool`。
