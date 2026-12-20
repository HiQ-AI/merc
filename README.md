# Merc

Merc 从原内部工具 `cc-pool` 更名开源而来。

让主控 Claude Code 会话自己管理独立终端中的 CLI worker，不必每次请人手动开终端。优先用 Claude Code 的 `ListAgents` / `SendMessage`；没有 `SendMessage` 时可用内置消息板。多个主控应使用不同的 `--owner`，让每个主控只看到自己的状态命名空间。

## Agent Skill

仓库内的 [merc Skill](skills/merc/SKILL.md) 是给 Claude Code 主控读取的操作规范，不是可执行文件。安装到用户级技能目录后，主控会在需要管理本地 CLI worker 时加载它：

```bash
skill_dir="$HOME/.claude/skills/merc"
if [ -e "$skill_dir" ] || [ -L "$skill_dir" ]; then
  printf 'Target exists; inspect it before updating: %s\n' "$skill_dir" >&2
  exit 1
fi
mkdir -p "$skill_dir"
cp skills/merc/SKILL.md "$skill_dir/SKILL.md"
```

Windows 在确认目标不存在后，使用 PowerShell 将同一 `skills/merc/SKILL.md` 复制到 `$HOME/.claude/skills/merc/SKILL.md`。CLI 与 Skill 都从同一 revision 更新；不要让安装指向会被回收的 worktree。

Skill 不会自动授予权限、不替代 `merc`，也不把普通 `README.md` 变成 Skill。主控必须为自己的控制会话选择一个稳定、唯一的 `--owner`，每次调用都传入；旧的无 owner 记录只作 legacy，不自动认领。

## 平台入口

- **macOS / tmux**：使用根目录的 Bash 脚本 `merc`，默认创建 detached 会话。
- **Windows 11 / PowerShell 7.2+**：使用单个 `merc.ps1`；默认启动隐藏的专属控制台，正常加载 PowerShell 7 profile，也支持显式终端 exe 和逐项 argv，以及按 name / UUID 恢复会话的 `resume`。完整安装、参数、安全边界和卸载见 [Windows 原生控制台手册](docs/manual/windows-native-console.md)。

## Windows 快速开始

Windows 运行时只需要 **单个 `merc.ps1`**，C# 辅助源码内嵌，同脚本承载内部 host，不依赖 `windows/` 目录。核对受信的本地源码后，把这一个文件复制到长期保留的位置。以下从完整 clone 取本地副本的示例不猜测 release 下载资产，也不会实际代为安装。

```powershell
$source = Join-Path (Get-Location) 'merc.ps1'
$pool = Join-Path $HOME 'merc.ps1'
$owner = [guid]::NewGuid().ToString('D')
if (Test-Path -LiteralPath $pool) { throw "Target exists; inspect it before copying: $pool" }
Copy-Item -LiteralPath $source -Destination $pool -ErrorAction Stop
& $pool help
& $pool --owner $owner --check open reviewer .
& $pool --owner $owner open reviewer .
& $pool --owner $owner list
```

前置条件为已安装的 PowerShell 7.2+，以及已安装、登录且可解析的 Claude Code；Windows 入口、运行和测试都使用 PowerShell，不依赖 Bash / WSL；项目目录仍须通过原生信任检查。Windows 入口仅支持当前 PATH 能解析到的原生 `claude.exe`；不执行 `.cmd`、`.ps1` 或 npm shim。npm 安装用户须先按 [Claude Code 官方安装说明](https://code.claude.com/docs/en/setup)安装原生版本。不需要 WSL、Windows Terminal、第三方包或管理员权限；工具不修改用户 PATH、profile 或全局 settings，也不要求放宽执行策略。若脚本被组织策略或下载标记拦截，按手册核对，不用全局 `Bypass` 绕过。

默认在隐藏的 Windows 经典控制台中运行当前 `pwsh.exe -File <self> --internal-host <bootstrap>`，正常加载 profile。执行 `& $pool --owner $owner view reviewer` 显示控制台，再执行一次隐藏。可用 `--terminal-path` 指定绝对 exe、重复 `--terminal-arg` 逐项传参；不猜 exe 名称或 backend。显式指定终端时由该终端决定窗口行为，`view` 只操作默认创建的控制台。`close` 仅结束自有 child 与 supervisor，不关闭 Windows Terminal 宿主或其他标签页。

终端选项适用于 `open` / `resume` 且必须在 command 前：`--terminal-path <existing absolute .exe>` 与重复的 `--terminal-arg <one argv value>`。没有 `{command}` 时，指定 exe 必须能承担 PS7 host，入口在其参数后追加 self/internal-host 命令；恰一个完整 `{command}` 时，该位置展开 `[current pwsh, -File, self, --internal-host, bootstrap]`。拒绝嵌入或多个 marker，不自动按 backend 转义。wrapper 可能重新解释 argv，工具只保证首进程 native argv；`--check` 不执行 wrapper，也不认证它的语义。wrapper 模式创建状态前拒绝 terminal path、managed pwsh、self、state path 或 terminal args 中的原始分号 `;`；直接 host 合法分号仍可用，Claude argv 仍由 bootstrap JSON 传递。WT 示例见手册。

产品单文件不需要额外 .NET SDK、单独的 `dotnet.exe` 或外置 runtime；完整 lifecycle 测试则另需现有 `dotnet.exe` / `Microsoft.NETCore.App` runtime、PowerShell 自带 Roslyn 和系统 Framework `csc.exe`，仅为测试前提，详见 Windows 手册。

全局选项必须在命令前：`& $pool [--owner controller-id] [--controller name] [--state-dir path] [--check] [--terminal-path absolute.exe] [--terminal-arg value]... open <name> [dir] [-- <Claude 参数>]`；恢复命令为 `& $pool [相同全局选项] resume <name> [claude-session-uuid] [dir] [-- <Claude 参数>]`，其他命令为 `list`、`compact <name> [单行说明]`、`clear <name>`、`close <name>`、`view <name>` 和 `help`。Windows 名称规则与 macOS 相同，但大小写视为同名。默认状态目录为 `$env:LOCALAPPDATA\merc`。

`--check` 只检查变更命令的前提条件，不创建状态、开窗、发送输入或关闭窗口，也不代表 Claude 已就绪。`clear` / `compact` / `close` 前仍须通过 `ListAgents` 确认目标 idle；`compact` 可能产生模型费用。**Windows 的 `close` 会强制结束自身持有的 Claude 子进程，不保证优雅退出；非 idle 绝不调用。** 发现额外附着进程时拒绝操作，不关闭整个进程树或其他进程；客户端独立确认 supervisor 退出后才删除记录。

Windows `open` 现在生成并记录 launch conversation UUID；外部关窗留下的 confirmed-closed record 可用 `& $pool --check resume reviewer` 再 `& $pool resume reviewer`。显式接管用 `resume <name> <uuid> <准确目录>`；`close` 会删 record，之后不能 name-only 恢复。`list` 的新五列显示 `open` / `closed` / `unverified` 和 Claude UUID，但不代表 model idle；live 或身份未确认记录不得被 resume 覆盖。**`/clear` 可能换 UUID，record 仍只记 launch 时的 conversation；name-only 不保证恢复 clear 后最新任务，须由用户显式提供新 UUID。** 目录 / 配置根 / transcript 仅元数据查验见 Windows 手册。

**发送 `clear` / `compact` 前，除 `ListAgents` 为 idle，还必须确认输入框为空、无等待确认，且无人同时输入或操作。工具不会清除手输草稿；斜杠命令可能与草稿拼成普通 prompt 并被提交，`--check` 也不保证草稿为空。条件无法确认时不要发送。**

以下各节介绍 macOS 入口；自动续跑和主控工作流两平台通用。

## 前置条件

- macOS 自带的 Bash 3.2、`jq`、`tmux`，以及已登录的 Claude Code 2.1.332 或更新版本。`tmux` 和 `claude` 须可从 `PATH` 找到。缺少依赖时用 `brew install tmux jq`。
- 工作目录须已经在 Claude Code 中被信任。未信任的目录会停在原生 workspace-trust 提示，不会自动批准。

## 安装

推荐克隆到自己会保留的位置，再建立软链。不要将软链指向会被回收的临时 worktree。

```bash
git clone https://github.com/HiQ-AI/merc "$HOME/merc"
mkdir -p "$HOME/.local/bin"
ln -s "$HOME/merc/merc" "$HOME/.local/bin/merc"
```

如果目标已存在，先检查它，不要直接用 `ln -sf` 覆盖。也可以只复制脚本：

```bash
install -m 755 "$HOME/merc/merc" "$HOME/.local/bin/merc"
```

确认 `~/.local/bin` 在 `PATH` 中；本工具不会修改 shell 配置。软链安装后在 clone 中执行 `git pull --ff-only` 即可更新；复制安装需要重新复制。

## 用法

Agent 主控使用以下带 `--owner <controller-id>` 的命令。同一控制会话始终传相同的 owner；后文未带 owner 的人工使用示例仅展示 legacy 兼容语法，不用于 agent 跨会话自动管理。

```bash
merc --owner <controller-id> open <name> [dir] [-- <claude 参数…>]
merc --owner <controller-id> resume <name> [claude-session-uuid] [dir] [-- <claude 参数…>]
merc --owner <controller-id> list
merc --owner <controller-id> compact <name> [单行说明]
merc --owner <controller-id> clear <name>
merc --owner <controller-id> close <name>
```

`open` 默认在**当前工作目录**启动，使用调用者的 Claude 配置，不强制任何权限模式。

`open` 和 `resume` 默认沿用本机 Claude 模型设置，使用中等思考档位（`--effort medium`），上下文到 472k token 自动压缩（`--autocompact 472k`）。在 `--` 后可单独覆盖任一项，例如 `-- --effort low` 不改变模型，`-- --model=opus --effort=high` 同时更换模型和档位。恢复时需重新指定覆盖值。

`open`、`resume` 前加 `--controller <主控会话名>` 时，worker 的系统提示会写明主控是它的直接上级：需要决定、确认、有异议或受阻时用 SendMessage 报给主控，不向用户提问、不停下等用户；权限弹窗和内置安全规则照常。提示文本写到状态目录里的 `controller-<name>.md`，用 `--append-system-prompt-file` 传入，避免长文本撑爆终端命令行；`resume` 另加 `--system-prompt-snapshot off`，否则恢复的会话会沿用首轮记录的旧系统提示。macOS 的提示还带上十条工作规矩：限定范围，不过度设计，不过度防御，不过度测试，不过度验证，不写注释和免责条款，审查只凭可复现的缺陷退回，汇报先结论后证据，本机只做编辑和 Git、构建走 CI、行为验证走 UAT 或集群，不动生产共享入口和生产 Helm release，生产变更先报主控确认。worker 一旦向用户提问，主控的会话间消息不能代答，任务就会卡住，这个选项从启动起避免这种情况。名称限制为 1–64 个 ASCII 字母、数字、点、下划线或连字符，且首字符为字母或数字。目录和各个参数独立引用，不经过 `eval`。

```bash
# 当前项目，沿用自己的 Claude 设置
merc open reviewer

# 指定已经信任的项目目录；空格路径也可用
merc open writer "$HOME/Projects/My Project"

# 只有调用者明确选择时才启用这个权限模式
merc open reviewer . -- --permission-mode bypassPermissions

# 其他 Claude 参数也可透传
merc open analyst . -- --model opus

merc list
merc compact analyst '保留当前目标、证据位置、未解决问题和下一步。'
merc clear analyst
merc close analyst
```

### 查看 worker

```bash
tmux -L merc attach -t <名字>
```

按 `Ctrl-b` 再按 `d`，detach 后 worker 继续运行。tmux 在同一 socket 下要求名称唯一；为不同 owner 的 worker 使用不同名称。`open` 和 `resume` 以干净的基础环境启动 tmux 和 worker，不继承调用会话的 Claude 或 Anthropic 环境变量。worker 的登录 shell 照常加载用户配置。macOS 自带 Bash 3.2 在 UTF-8 locale 下可直接使用 `--controller`。状态记录绑定 tmux session 及其启动 ID。

### 自动续跑（macOS / Windows）

`open` / `resume` 通过 `--settings` 为该 worker 加载 owner 状态目录中的 `settings-<name>.json`。其中 `StopFailure` 负责重试，`Stop` 更新 `turn-<name>.json`，不改项目或用户的 Claude 配置；`--settings` 不再从额外 Claude 参数透传。Windows 同样需要 Claude Code 2.1.332 或更新版本。

连接中断、超时、HTTP 5xx 和 overloaded 在 Claude 自身结束当前请求后触发。hook 用 `asyncRewake` 在 30、60、120 秒后唤醒模型继续；每个 Claude session ID 在滚动 10 分钟内最多 3 次。限流、鉴权、无效请求、内容错误，以及无法识别为瞬时错误的 `unknown` 不重试。

### 恢复会话

tmux 会话被关闭或机器重启后，Claude 的对话记录仍在本机，`resume` 会新开一个受管会话，用 `claude --resume <uuid>` 接着原对话：

```bash
# merc 开过的会话：open 时已记录 Claude session ID，直接按名字恢复
merc resume reviewer

# 不是 merc 开的会话：给出它的 session UUID 和当初的工作目录来接管
merc resume reviewer 2d9e08d8-b7aa-4987-a614-7d5fafc9ee34 "$HOME/Projects/app" -- --permission-mode bypassPermissions
```

- `open` 会生成 UUID 并以 `--session-id` 启动，状态记录第三行保存它；`list` 同时列出记录状态和对应的 Claude session。macOS STATE：`open` = 受管 pane 内有 Claude CLI；`exited` = pane 还在但 Claude 已退出；`closed` = 原会话不存在；`unverified` = 无法检查或该会话有额外窗口 / pane。它不代表 busy/idle，后者看 `ListAgents`。
- 只有在记录对应的会话已经不存在时才允许 `resume`；还开着就报错，不会重复接同一个对话。
- 恢复前检查 `${CLAUDE_CONFIG_DIR:-~/.claude}/projects/<目录>/<uuid>.jsonl` 是否存在：Claude 按工作目录存放对话，目录给错就找不到，脚本会在开会话前报错。
- 权限模式等参数不会从旧会话继承，需要时在 `--` 后重新给出。
- `close` 会删除记录，关掉之后不能再按名字恢复（仍可用 UUID 接管）。
- 找 UUID：对话记录是 `~/.claude/projects/<目录>/` 下的 `<uuid>.jsonl`，可按修改时间或内容（例如发给该会话的某句消息）定位。

macOS 与 Windows 版均支持 `resume`，但实现与状态边界分别见各平台说明。Windows 版使用 `merc.ps1 resume <name> [claude-session-uuid] [dir] [-- <Claude 参数>]`；Windows 复杂路径、配置根、transcript 元数据和 legacy record 规则见 [Windows PowerShell 终端手册](docs/manual/windows-native-console.md)。

额外参数必须放在 `--` 后。这个入口只面向交互 CLI：脚本会在创建状态或 tmux 会话前拒绝 `-p/--print`、`--bg/--background`、覆盖 `-n/--name` 的参数，以及会话选择参数 `-r/--resume`、`-c/--continue`、`--session-id`、`--fork-session`（由 `open`/`resume` 负责），包括 `--name=other`、`-nother`、`-cp` 等附值/组合形式。`--permission-mode`、`--model` 等正常参数仍可透传；不确定的短选项写法请改用长选项。脚本不会读取或复制你的 Claude、CC Switch 配置或任何凭据，也不会修改全局 settings。

## 共享消息板（macOS / Windows）

用同一个 `--owner`，把 `--controller lead` 中的 `lead` 作为收件人。没有 `SendMessage` 时，worker 用 `post` 发进展、`ask` 等拍板，最终仍在本轮回复里写结论。Windows 将 `merc` 换成 `& $pool`。

```bash
merc --owner demo msg post --from w --to lead --kind info '已定位'
merc --owner demo msg ask --from w --to lead --timeout 600 --notify '采用方案 A？'
merc --owner demo msg watch --for lead --after 1 --worker w:0 --timeout 3600
merc --owner demo msg reply --from lead --to-msg <ask-id> '采用 A'
merc --owner demo msg inbox --for lead --after 2
merc --owner demo msg log --limit 20
```

正文可换成 `--file <path>` 或 `-`（标准输入）。`post` 支持 `post|info|done` 和 `--to all` 广播。`ask` 默认等 600 秒，`watch` 默认 3600 秒，0 不限时，超时退出 124。`--notify` 尝试系统通知（Windows 有 BurntToast 时）。

`inbox` 和 `watch` 用 `--after` 排除已处理的消息序号（默认 0）。`watch` 每 0.5 秒检查消息和可重复的 `--worker name[:seq]`，优先返回 `bus`，否则返回 `merc` 终态。每个 worker 独立记录最近一次 Stop；省略序号时用发送前的序号、当前终态序号或 0。下次监听分别传回消息和 worker 的序号。

`messages.jsonl` 仅追加显式通信，不记执行过程，不标已读。消息是明文，不要发送凭据。等待期间不占用消息锁或会话锁。

## 主控归属与启动策略（两平台通用）

- 所有 agent 调用均使用 `--owner <controller-id>`，放在命令前。owner 为 1–64 个 ASCII 字母/数字/点/下划线/连字符，首字符为字母或数字，两平台均归一化为小写。同一控制会话固定一个随机 ID，压缩/恢复后从 handoff 接回，不重新生成，也不复用别的主控的 ID。worker 名称仍加 owner 的短随机前缀，避免原生通信工具中的同名歧义。
- macOS 使用 `~/.local/state/merc/owners/owner-<owner>.state/`；Windows 使用 `<state-dir>/owners/owner-<owner>.state/`（默认根为 `$env:LOCALAPPDATA\merc`）。固定前后缀避免 owner 恰好是 Windows 设备名或带尾点时造成路径别名。`list`、name-only `resume`、`clear`、`compact`、`close` 都只寻址当前 namespace。不带 owner 的旧命令继续只访问原始根目录，不会看到或管理新 namespace；有 owner 的命令不会自动认领 legacy 或其他 owner 的记录。
- owner 是防误操作的非 secret 标签，不是本机同用户间的安全边界。不要通过换 owner、移记录、复制 UUID 或直接改状态来绕过拒绝；`ListAgents` 可见/idle 不等于有权使用。用户明确分配的外部会话也只在所授权工作范围内使用，不自动接管生命周期。
- CLI 继续不强制任何权限。**已经授权的无人值守 worker** 在 `open` / `resume` 都显式传 `-- --permission-mode bypassPermissions`；不依赖默认配置或历史参数。bypass 仅决定执行时是否弹权限提示，不扩大任务/发布/通知权限，不能借子会话完成当前宿主拒绝的操作。未授权或策略阻止 bypass 时报告阻断，不偷偷改全局设置或降级后声称无人值守成功。
- 任意 UUID 的 `resume` 是显式接管能力，只允许恢复本主控自己的对话或用户明确授权恢复的对话。namespace 不是跨主控或外部终端的全机 conversation 锁；恢复前核对原实例确已关闭、同一 UUID 没有在别处运行。

```bash
merc --owner 8eaec831-17ab-4d48-838b-09494540feaa open 8eaec831-reviewer . -- --permission-mode bypassPermissions
```

```powershell
& $pool --owner '8eaec831-17ab-4d48-838b-09494540feaa' --check open 8eaec831-reviewer . -- --permission-mode bypassPermissions
```

示例 owner 只是示意，不要复制成所有主控共用的固定 ID。Windows 先 `--check`，通过后去掉 `--check` 执行；macOS 不支持 `--check`。

## 推荐主控工作流

1. 选择并保存本控制会话的唯一 owner；`merc --owner <controller-id> open <唯一-worker-name> <已信任项目> -- --permission-mode bypassPermissions` 创建已授权的无人值守会话。
2. 用 `ListAgents` 确认同名会话已出现；启动成功只表示终端命令已送达，不保证 Claude 已登录、通过信任提示或完成初始化。
3. 用 `SendMessage` 派发明确任务，并带 `notify_when_idle: true` 订阅一次性通知；每次通知后重新订阅。不要把带凭据的任务写进启动命令或 `/compact` 说明。worker 死亡的发现与恢复见下节。
4. 对 `clear` / `compact` / `close`，**使用相同 `--owner`，先确认归属，再用 `ListAgents` 确认该会话 idle**；发送 clear/compact 还要确认输入框为空、无待确认弹框及并发操作者。无法确认就不发。脚本不把终端有无输出当成模型是否空闲的判断。
5. 操作完成后核实结果。`compact` 只是发送原生 `/compact`，可能产生模型费用；空会话会返回 `Not enough messages to compact`。`clear` 清掉活跃上下文，不代表删除历史文件。
6. 只对已结束、不再需要的空闲会话执行 `close`，再用 `ListAgents` 确认消失。

不应在会话正写文件、运行测试、等待权限/信任确认或执行其他任务时清空、压缩或关闭它。没有建立本机跨会话通道时，`ListAgents` 可能不列出该会话；先解决连接问题，不要由标题猜测空闲状态。

## worker 退出或死亡的发现

先用原生机制，不另建调度服务。2026-10-30 在 macOS / iTerm2 / Claude Code 2.1.314 上实测：

- `SendMessage` 的 `notify_when_idle: true` 只发一次通知。主控在一个回合内时不显示通知，回合结束、主控空闲后才集中送达。
- 用 `merc close` 关掉的 worker 和被 SIGKILL 的 worker，通知同样写 “is idle now”，与正常完成无法区分。所以每条通知都要对账：`ListAgents`（或 `claude agents --json`）中已不存在，且 `merc --owner <id> list` 为 `closed`，即为死亡或被关闭。
- 主控需要在一个长回合里持续工作时，为每个 worker 起一个宿主后台命令：轮询 `claude agents --json`，worker 名字消失即退出；后台命令的退出会在回合中途唤醒主控。实测在关闭后 9 秒内报告。不要循环调用 `merc list`，它每次都会占用 owner 锁。
- 恢复时沿用同一 owner、名字、目录和启动参数，然后告诉 worker 它被重启过，先核对工作树再继续。同一原因反复死亡时停止并报告，不做 respawn 循环。完整流程见 [Skill](skills/merc/SKILL.md)。

## 所有权与安全边界

- 受管 `.session` 记录包含 tmux session ID、工作目录、Claude session ID 和 tmux 启动 ID。`list` 只显示当前 owner 的记录，不接管同名手工会话。
- `clear` / `compact` 只向记录对应的 Claude pane 发送命令；发现额外窗口或 pane 时拒绝变更。`close` 仅关闭记录对应的 tmux 会话。
- 升级前用旧版关闭 iTerm2 worker。新版遇到旧 iTerm 记录会报错并退出；手动关对应的 tab 后移除对应记录，不会迁移。
- 命令用短时目录锁串行化；若进程被强制终止留下 `.lock`，先确认没有本工具命令运行，再移除该空目录。
- 这是当前本机用户的便利工具，不是不同用户/恶意本机进程之间的权限隔离。不要修改状态文件来接管别人开的标签。

## 验证

```bash
bash -n merc
shellcheck -S style merc tests/arguments.bash
bash tests/arguments.bash
python3 -I tests/ownership.py
python3 -I tests/msg.py
```

`tests/ownership.py` 使用临时 HOME、假终端/进程边界和假 Claude 验证 owner 隔离、legacy 不自动认领、open/resume 权限参数与安全目录，不会开真实终端或调用模型。PowerShell 7.2+ 可运行 `pwsh -NoProfile -File tests/owner-parser.ps1` 检查语法、owner 参数与 namespace 选择；它不代替真实 Windows ACL/console lifecycle。

macOS 使用 tmux 3.8、Claude Code 2.1.332 实测 detached `open`、双向 `SendMessage`、真实 `/compact`、`/clear` 切换 UUID、`close` 与 `list`。本机故障端口实测断流唤醒及重复 503 在三次续跑后停止。

## 卸载

1. 先列出受管会话；确认 idle 后逐个 `merc close <name>`。
2. 检查 `~/.local/bin/merc` 确为自己安装的软链或副本，再删除它。
3. 如不再使用，可删除自己的 clone。状态目录中没有需要保留的记录后，再删除 `~/.local/state/merc/`。

卸载不修改 Claude 配置、不注销账号、不删除 Claude 历史，也不关闭未受管的终端标签。
