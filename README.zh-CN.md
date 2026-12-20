# Merc

同时运行多个本地 Claude Code 会话，不用切换终端就能收发消息。

[English](README.md)

[![License](https://img.shields.io/badge/license-Apache--2.0-blue.svg)](LICENSE) [![CI](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml/badge.svg)](https://github.com/HiQ-AI/merc/actions/workflows/ci.yml)

## 主要功能

- 在可信项目中启动具名会话，重启后可继续原来的对话。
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

在 macOS / Linux 上，准备好 `tmux`、`jq` 和 `uuidgen`，登录 Claude Code 2.1.332 或更高版本，在可信项目目录中运行：

```sh
owner=$(uuidgen)
merc --owner "$owner" open "review-$owner" .
merc --owner "$owner" list
```

用 `tmux -L merc attach -t "review-$owner"` 查看会话。任务完成、会话空闲后，运行 `merc --owner "$owner" close "review-$owner"` 关闭。Windows 用户运行 `merc help`，详见[手册](docs/manual)。

## 与 AI Agent 配合使用

让主控加载 [Merc 技能](skills/merc/SKILL.md)，同一任务始终使用同一个 owner ID。分派任务前先确认会话已就绪，`list` 只显示会话记录，无法判断 Claude 是否在等待输入。

## HiQ 工具套件

各工具独立安装、独立使用，通过[命令约定 v1](https://github.com/HiQ-AI/cortex-cli/blob/main/command-contract-v1.md) 协同工作。

| 工具 | 定位 | 账号要求 |
| --- | --- | --- |
| [Fixer](https://github.com/HiQ-AI/fixer) | 人与 AI Agent 共用的任务账本与交接流 | 自部署 |
| **[Merc](https://github.com/HiQ-AI/merc)** | 本机多终端会话池与共享消息板 | 纯本机 |
| [Comms](https://github.com/HiQ-AI/comms) | 常驻 IM 消息守望守护进程与 CLI | 纯本机（需 `dws`） |
| [Handler](https://github.com/HiQ-AI/handler) | 数据库只读查询、临时提权与变更审批网关 | 自部署 |
| [Cortex CLI](https://github.com/HiQ-AI/cortex-cli) | 按清单安装、升级与自检各工具的管家入口 | 纯本机 |
| [Tinker](https://github.com/HiQ-AI/tinker) | LCA 数据集编辑器 CLI 与 stdio MCP 客户端 | 需 HiQ Editor 账号 |
| [Environmental Data](https://github.com/HiQ-AI/environmental-data) | 可溯源 LCA 背景库与已发布 EPD 检索 CLI | 需 HiQ 账号（EPD 公开） |

完整生态与协作架构见 [github.com/HiQ-AI](https://github.com/HiQ-AI)。

## 安全与许可

会话记录和消息保存在本机，macOS 默认位置为 `~/.local/state/merc`，Windows 为 `%LOCALAPPDATA%\merc`。owner ID 用于分组，不是凭据。Merc 不复制 Claude 凭据，也不修改全局设置。采用 [Apache-2.0](LICENSE) 许可。

Merc 原名 `cc-pool`。
