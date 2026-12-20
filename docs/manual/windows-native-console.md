# Windows PowerShell 终端

`merc.ps1` 让主控 Claude Code 会话在 Windows 11 / PowerShell 7.2+ 中管理自己创建的交互会话。Windows 运行时只有这一个脚本：C# host 源码内嵌，内部 host 也执行同一个文件，不提取外置脚本或 DLL。会话发现、通信和 idle 核对仍使用 Claude Code 的 `ListAgents` / `SendMessage`；本工具只负责打开、列出、压缩、清空和关闭受管会话。

## 平台与前提

- 使用 **PowerShell 7.2+**，不是 Windows 自带的 Windows PowerShell 5.1；入口使用当前 PowerShell 安装目录中的原生 `pwsh.exe`，运行时只需单个 `merc.ps1`，默认控制台使用 Windows 自带的 `conhost.exe`，不依赖 Windows Terminal。
- 已安装并登录 Claude Code，当前 PATH 可解析到原生 `claude.exe`。本轮只支持原生可执行文件，明确拒绝且不执行 `.cmd`、`.ps1` 或 npm shim，不通过 `cmd /c` 兜底。npm 安装用户须先按 [Claude Code 官方安装说明](https://code.claude.com/docs/en/setup)安装原生版本；本工具不代为安装或修改 PATH。
- 工作目录真实存在，并已在 Claude Code 中被信任。未信任目录仍停在原生 workspace-trust 提示，不会自动批准。
- 不需要 WSL、Windows Terminal、tmux、额外第三方包或管理员权限；不要以管理员运行来解决普通安装问题。

默认打开隐藏的专属 Windows 经典控制台，使用正常 PowerShell 7 profile。使用 `& $pool --owner $owner view <name>` 显示，再执行一次隐藏。显式指定 `--terminal-path` 或 `--terminal-arg` 时沿用该终端的窗口行为；`view` 只操作默认启动的控制台。

**输入安全前提：发送 `clear` / `compact` 时必须同时满足 `ListAgents` 为 idle、输入框为空、无等待确认，且无人同时输入或操作。工具不会清除已有草稿，斜杠命令可能与草稿拼成普通 prompt 并被提交。`--check` 不检查草稿或人工操作；无法确认这些条件时不要发送。**

产品入口和内部 host 使用 PowerShell 7.2+；`Add-Type` 通过 PowerShell 自带能力加载同脚本内嵌的 C# Win32 辅助代码。产品只需单个脚本、PowerShell 7.2+ 及原生 Claude，不需要额外安装 .NET SDK、单独部署 `dotnet.exe` 或外置 runtime，也不依赖 Bash / WSL。完整 lifecycle 的编译 / 执行前提是测试专用条件，见后文，不属于产品安装依赖。

## 单文件与内部 host

同脚本通过 `--internal-host <bootstrap>` 进入私有运行分支；只有这个 token 位于首个参数且总共恰两个参数时才 dispatch。普通 terminal / Claude argv 中的字面 `--internal-host` 不会触发该分支。它不是公共子命令，不应手工调用。

内部 host 在读取 JSON、编译或写诊断前，核对绝对 `startup-<32 hex>/bootstrap.json`、已存在的私有 state/startup 父目录及 bootstrap 文件的 owner/ACL，并拒绝 reparse 路径与预先存在的诊断目标。首参数 / 参数数或上述私有路径校验失败时，不创建状态、锁、诊断或 child；私有路径验证通过后的编译 / 运行错误才可写本次诊断。正常分支用 `Add-Type` 加载内嵌 C#，不释放外置代码文件。public control / `list` 可能按需加载小型 pipe identity 辅助类型，因此“不提取外置 runtime”不等于所有检查都绝不编译辅助类型。

## 正常启动与 profile

默认由 `conhost.exe` 创建隐藏的独立控制台，启动 `pwsh.exe -File <absolute self> --internal-host <bootstrap>`。不传 `-NoProfile` 或 `-NonInteractive`；Claude 退出后 supervisor 一并退出。

用户 profile 是受信任的用户代码，先于同脚本的内部 host 分支执行。30 秒 takeover lease 只从 supervisor 脚本开始，不覆盖 profile 的 `Read-Host`、慢启动或死循环。入口首次连接约 20 秒超时时，会报告可取得的 launcher 路径或 PID / start ticks，并提示 profile 可能仍在运行；wrapper 可能立即退出或不返回 Process 元数据，该诊断不能当作 supervisor 身份。不会终止整个 Windows Terminal 或进程树，也不能声称已全部清理。入口会清理本次 bootstrap：只有在清理发生时 supervisor 尚未读取该文件，后续读取才会因文件不存在而失败退出。若 supervisor 已读入 JSON、仍在 `Add-Type`，它可能在客户端超时后短暂迟启动 child，再由未确认接管的 30 秒租约负责清理自己持有的 child；删除 bootstrap 不是原子取消，不能保证消除所有迟启动竞态。profile 若仍停在 `Read-Host` 或循环中，启动窗口可能继续保留，应结合 launcher 诊断和真实 pipe-server 身份核对，不能认领或结束 wrapper / broker 的其他进程。

启用正常加载不等于已验证自定义 profile 的执行效果；本机只读核对的 `CurrentUserCurrentHost` profile 存在且为 0 字节，因此不能证明自定义内容的执行效果，也不代表其他 scope 的 profile 已核对。若 profile 重定向标准句柄或留下额外附着进程，所有权检查可能拒绝输入 / 关闭；工具不会绕过检查或自动改写 profile 来兼容。

## 安装与只读预检

在普通用户的 PowerShell 7.2+ 中核对环境；这些命令不会启动 Claude：

```powershell
$PSVersionTable.PSVersion
Get-Command pwsh -CommandType Application
Get-Command claude -CommandType Application
Get-ExecutionPolicy -List
```

`Get-Command` 只表明本机能解析命令，不证明启动器受支持、账号已登录或 Claude 已就绪。进程级执行策略只对对应进程有效，不代表新终端或其他机器的策略。

从受信的本地源码仅复制 `merc.ps1` 到长期保留的位置，不需要部署完整 clone。下面假定当前目录已有经核对的源脚本；先检查目标，不覆盖已有文件，不猜测 release 下载资产。

```powershell
$source = Join-Path (Get-Location) 'merc.ps1'
$pool = Join-Path $HOME 'merc.ps1'
if (Test-Path -LiteralPath $pool) { throw "Target exists; inspect it before copying: $pool" }
Copy-Item -LiteralPath $source -Destination $pool -ErrorAction Stop
& $pool help
```

`merc.ps1` 已包含完整运行时代码，不需要已删除的 `windows/ConsoleHost.ps1` / `windows/ConsoleHost.cs`，也不应从别处补回这些文件。临时 bootstrap、会话记录和诊断 JSON 是状态数据，不是需要下载的源码依赖。这里的 `$pool` 只是当前 PowerShell 会话中的路径变量，不写用户 PATH、profile 或 Claude 全局 settings；新终端需要重新赋值或直接用完整路径调用。

若执行策略拒绝运行，先检查 `Get-ExecutionPolicy -List` 与报错所指文件。组织的 `MachinePolicy` / `UserPolicy` 应交由组织流程处理；下载标记或签名问题应在核验来源及脚本后，按组织要求针对对应文件处理。不要全局修改执行策略，不使用 `-ExecutionPolicy Bypass`、管理员终端或递归解除下载标记来绕过限制。

## 命令与参数

以下示例都在 PowerShell 7.2+ 中运行，假定 `$pool` 已按安装步骤赋值。

```text
& $pool [--owner controller-id] [--state-dir path] [--check] [--terminal-path absolute.exe] [--terminal-arg value]... open <name> [dir] [-- <claude args...>]
& $pool [--owner controller-id] [--state-dir path] [--check] [--terminal-path absolute.exe] [--terminal-arg value]... resume <name> [claude-session-uuid] [dir] [-- <claude args...>]
& $pool [--owner controller-id] [--state-dir path] list
& $pool [--owner controller-id] [--state-dir path] [--check] compact <name> [single-line instructions]
& $pool [--owner controller-id] [--state-dir path] [--check] clear <name>
& $pool [--owner controller-id] [--state-dir path] [--check] close <name>
& $pool [--owner controller-id] [--state-dir path] view <name>
& $pool help
```

- `--state-dir`、`--check`、`--terminal-path`、`--terminal-arg` 都必须放在 command 前；终端选项适用于 `open` / `resume`，不隐式沿用旧 terminal args。`--` 后的参数才会传给 Claude，不用环境变量替代请求参数。
- `open` 的目录默认为调用时的当前工作目录，不是仓库或脚本所在目录；路径有空格时按 PowerShell 规则作为一个参数引用。
- 名称为 1-64 个 ASCII 字母、数字、点、下划线或连字符，首字符必须为字母或数字；Windows 大小写视为同名，例如 `Reviewer` 与 `reviewer` 不能同时创建。
- `open` 生成新的 launch conversation UUID，以 `-n <name> --session-id <uuid>` 启动交互 CLI；`resume` 使用 `-n <name> --resume <uuid>`。两者沿用调用者原有 Claude 配置，不强制任何权限模式，不读取或复制 Claude / CC Switch 的配置及凭据。
- `open` / `resume` 禁止透传 `-p/--print`、`--bg/--background`、覆盖 `-n/--name`，以及 `--resume`、`--continue`、`--session-id`、`--fork-session`、`-r` / `-c` 等会话选择参数，含 `=`、附值及短选项组合形式；工具负责选择 conversation，不能再从 Claude argv 覆盖。例如 `--name=other`、`-nother`、`-cp` 都拒绝。正常 Claude 参数只能放在 `--` 后；不确定的短选项请改用长选项。
- 客户端在创建状态前拒绝目录、状态路径及压缩说明中的 C0 控制字符（U+0000-U+001F）和 DEL（U+007F）。额外 Claude 参数只拒绝 Windows 命令行无法表示的 NUL（U+0000）；其他控制字符仍作为各自参数传输，不写入控制台输入缓冲区。
- `compact` 的单行说明最多为 4096 个 UTF-16 代码单元；runtime 的控制字符检查也只拒绝 C0 + DEL，不额外拒绝 C1 或 U+2028 / U+2029。超过长度上限或包含被禁字符时明确拒绝，不截断，也不发送斜杠命令输入。控制通道一连接只处理一条请求，JSON 请求上限为 64 KiB。不存在任意 shell 指令或任意终端输入子命令；不要把凭据写进启动参数或压缩说明。

```powershell
# 当前项目，先零副作用检查，再明确创建会话
& $pool --check open reviewer .
& $pool open reviewer .

# 已信任的空格路径，各参数独立传递
& $pool --check open writer 'D:\Projects\My Project' -- --model opus
& $pool open writer 'D:\Projects\My Project' -- --model opus

& $pool list
```

只有调用者明确选择时才使用权限模式参数，例如 `-- --permission-mode bypassPermissions`；这不是安装要求，也不改变 PowerShell 执行策略。

## 恢复已关闭的会话

Windows `resume <name> [claude-session-uuid] [dir] [-- <Claude 参数>]` 新开一个受管 supervisor / Claude child，使用指定 conversation UUID；不是重连到原 PID、旧窗口或 pipe。`open` 保存 `claudeSessionId`，UUID 输入为标准带连字符 D 型（允许大小写十六进制），选定后转小写保存；它不是 `ListAgents` 地址、PID 或 pipe token。

恢复已有记录时，UUID 及未显式给出的目录默认取该 name 的 record。没有 record 时必须显式提供 UUID，目录省略才使用当前目录；建议明确给出 conversation 原来的准确目录，给错目录会在开窗前找不到目标 transcript。旧 v1 record 缺少 `claudeSessionId` 时不能 name-only 恢复，但仍可 `list` / control，显式提供已知 UUID 后可接管。目录若恰好长得像 UUID，应使用明确 UUID 和绝对目录避免位置参数歧义。

```powershell
# 仅在 list 显示 reviewer 已 closed 且记录仍保留时
& $pool --check resume reviewer
& $pool resume reviewer

# 显式接管：替换成自己已知的真实 UUID 与原目录；不会猜最新 conversation
$conversation = '2d9e08d8-b7aa-4987-a614-7d5fafc9ee34'
& $pool --check resume restored $conversation 'D:\Projects\My Project' -- --model opus
& $pool resume restored $conversation 'D:\Projects\My Project' -- --model opus
```

**只允许替换 confirmed-closed 的已有 supervisor 记录。** 活进程、PID / start ticks 冲突、权限未知、pipe 拒绝或无法确认，都不能作为“已关闭”覆盖。同一 state 下其他 name 已持有同一 UUID 且不是 closed 时也拒绝；不能把另一 name 的 active / unverified conversation 接过来。`open` 遇到 closed record 仍拒绝，要求显式 `resume` 或核对后处理旧记录，不静默复用。

terminal globals、`--check` 和 Claude argv 都适用于 resume，但历史 record 不保存 / 复用原先的 terminal args、权限模式或 Claude 额外参数；调用者每次显式选择。恢复完成仍须用 `ListAgents` 重新核对新会话身份、ready 与 idle，`Resumed` 回执不能证明 Claude 已完成恢复。

`close` 正常完成后仍删除 name record；要随后恢复，请在关闭前保存 conversation UUID 与准确目录，关闭后用显式 UUID 接管。外部关窗 / 退出后若 record 留存且 supervisor 确认 closed，才可 name-only resume。

**`/clear` 可能让 Claude 换用新的 conversation UUID。record 只记 launch 时选定的 UUID，不追踪后续 clear 产生的新 conversation。** 因此 name-only resume 不保证恢复 clear 后最新任务；需要用户明确提供新的 UUID 与准确目录。工具不扫描正文、不按最新 jsonl 或修改时间猜 UUID。

## list 五列、记录与并发边界

`list` 只读保留的 record，输出五列：

```text
NAME    STATE    PROCESS_ID    CLAUDE_SESSION    DIRECTORY
```

`open` 表示 PID / start ticks 匹配，且私有 pipe 身份及 childAlive 已核对；`closed` 仅在确认原 PID 不存在 / 原进程已退出时显示；`unverified` 包括同 PID 不同启动时间、权限未知、pipe 拒绝、无法确认等情况。不把通信失败当作已关闭；这三种状态都不是 model idle / ready，仍用原生 `ListAgents` 确认。

record 仍为 v1，`claudeSessionId` 是可选 UUID 字段；新 open 保存 canonical 小写 D 型 UUID，旧记录未保存 UUID 时 `CLAUDE_SESSION` 显示 `-`。legacy 记录仍可 list / control；不能从旧 PID、标题或最新 jsonl 反推它原来的 UUID。

在同一个 state 目录内，其他 name 的相同 UUID 若非 closed 则拒绝 resume，并在持锁后和新 supervisor 发布前重检；这个防重复范围不跨其他 state 目录。按 name 恢复时，先验证旧记录已 confirmed-closed，再核对 UUID / 目录 / transcript；已存 live 或 unverified 记录不能替换，显式 UUID 也不能绕过该条件。

工具短时排他持锁，认证新 supervisor 后用完整临时 JSON 原子替换旧记录。发布前失败不会由本次启动替换旧记录，也不会回滚其他 writer 已作的修改；snapshot 指纹可以发现检查前已发生的外部修改 / 删除并拒绝覆盖，但它不是对绕开锁 writer 的 CAS，不能消除最后检查与替换之间的竞态。新记录已发布后若 takeover ping 应答失败，保留的是新记录供核对，不恢复旧记录来隐藏新进程。

## Windows transcript 与配置

resume 只检查准确工作目录对应 key 下、指定 UUID 的 `<uuid>.jsonl` 文件元数据，不读正文、不核验摘要 / 对话内容，也不扫描其他 project 或 UUID。文件存在只证明预检前提，不证明 Claude 已接受该 transcript 或历史内容完整。

工作目录先拒绝 reparse，再通过 Windows `GetFinalPathNameByHandleW` 取得 canonical final path，保留实际大小写与盘符 / root；扩展前缀规范化为普通 drive / UNC 形式，不手工 lower-case 或裁掉根分隔符。project key 按 canonical 路径的每个 UTF-16 code unit，把 ASCII `[A-Za-z0-9]` 以外的单元替换成 `-`，ASCII 大小写保持原样。key 长度不超过 200 时原样使用；超过时取前 200 单元，再追加 `-` 与原 canonical 路径的 Java 风格有符号 32-bit `31 * hash + unit` 的绝对值 base36 后缀。空格、标点和 Unicode 也按这条规则处理，不套用 Mac 的目录编码，不靠猜 key 恢复。

仅尊重已有配置，不设置新环境变量：`CLAUDE_CONFIG_DIR` 未设置时用 `$HOME/.claude`；已有值须非空、无 C0 / DEL 且为 absolute path，然后做 NFC 及全路径规范化。显式空值或 relative path 拒绝，不回退猜目录。非空 `CLAUDE_CODE_PROJECT_DIR_NAME` override 在 Windows resume 中拒绝，防止定位到工具不支持的项目 key。

配置根本身及其祖先不得是 reparse。唯一受控例外是精确的 `<config-root>/projects` 根可经已有 junction 解析到物理 projects 根；解析后的物理根及其祖先、project key 目录、目标 UUID 文件仍逐级拒绝 link / reparse。不泛化跟随任意路径，不创建、修改或删除用户 junction。准确 config / canonical project key / UUID 路径检查失败时直接报错，不搜索 transcript 正文、其他配置根或最新 jsonl 兜底。

## 终端路径与逐项 argv

`--terminal-path` 必须是已存在的绝对 `.exe` 路径，路径拒绝 C0 + DEL。仅提供 `--terminal-arg` 时以调用这个工具的 PowerShell 安装目录下的 `pwsh.exe` 为显式 host。没有这两种选项时使用系统 `conhost.exe` 创建隐藏控制台。每次 `--terminal-arg <value>` 只提供一个 argv 值，按出现顺序保留；含空格或元字符时使用 PowerShell 引号，不把多个 argv 合并成一段命令行。terminal args 拒绝 NUL，其他值不作 shell 求值。这些终端选项适用于 `open` 和 `resume`；恢复时要显式重新提供，不从历史 record 继承。

**无 marker = host 角色。** 没有完整 `{command}` 参数时，入口在用户的 terminal args 之后追加 `[-File, absolute self, --internal-host, bootstrap]`。调用者必须确认指定 exe 能按 PowerShell 7.2+ host 的语义处理这些参数；工具只检查路径 / 类型，不按 exe 名认证其是否兼容。默认 host 不额外禁用 profile；用户显式传给 host 的选项可能改变它的启动行为。

```powershell
$ps7 = Join-Path $PSHOME 'pwsh.exe'
& $pool --terminal-path $ps7 --check open ps7-review .
```

**恰一个完整 marker = wrapper 角色。** 单独的 `--terminal-arg '{command}'` 在原位置展开 `[current managed pwsh, -File, absolute self, --internal-host, bootstrap]`，前后 terminal args 顺序不变。拒绝多个完整 marker，也拒绝把完整 `{command}` 嵌进其他文本；不做字符串插值、不按 backend 名猜角色或拼接 shell 源码。

```powershell
$wt = (Get-Command wt -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$terminal = @('--terminal-path', $wt,
    '--terminal-arg', '-w', '--terminal-arg', 'new',
    '--terminal-arg', 'new-tab', '--terminal-arg', '{command}')
& $pool @terminal --check open wt-review .
& $pool @terminal open wt-review . -- --model opus
```

这只是本机解析绝对 WT 路径、请求 `-w new new-tab` 的显式配置，不写死安装目录或 profile GUID，也不让工具自动选择 backend。未安装 WT 时，先决定是否需要这个 wrapper；默认控制台不依赖 WT。

**wrapper 的二次解析不是原生 argv 保真保证的一部分。** WT 会重新拆分原始 `;`，即使它在第一层 Windows argv 中已正确引用。为避免已知风险，wrapper 模式在创建状态前拒绝以下任何值中的原始分号：terminal exe 路径、managed pwsh 路径、self 脚本路径、解析后的 state 路径、任一 terminal arg。由此生成的 bootstrap 路径也不会带原始分号。直接 host 模式不受这条 wrapper 专属限制；合法分号仍按参数传输。Claude argv 通过 bootstrap JSON 交给 child，不属于此项 wrapper 分号限制。

`\;` 是 WT 自身的一种解释方式，不是跨 wrapper 的通用转义；工具不自动做这类替换，不采用 backend 专属兜底。拒绝 raw `;` 也不代表任意 wrapper 的其他语法已安全保真：只保证第一层 `ProcessStartInfo.ArgumentList`，wrapper 如何解释参数须独立核对。`--check open` 不执行 wrapper、不检查其真实解释行为，也不证明能创建可控制的 PowerShell 会话。

## 零副作用检查

`--check` 用于 `open`、`resume`、`compact`、`clear`、`close` 等变更命令，检查参数、启动前提或受管目标，不创建状态目录或记录、不开控制台、不启动 Claude、不发送斜杠命令，也不关闭窗口。

```powershell
& $pool --check open reviewer .
& $pool --check compact reviewer '保留目标、证据位置和未解决问题。'
& $pool --check clear reviewer
& $pool --check close reviewer
```

检查成功不代表已经执行操作，也不保证稍后的目标状态不变；真实命令会重新核对目标。终端路径存在不证明它是兼容 host / wrapper，检查不会执行 wrapper 或认证其二次解析。`--check open` / `--check resume` 不启动 runtime，因此不能覆盖运行时的全部校验；resume 检查还会核对 UUID、record identity、准确目录 transcript 元数据及已有配置边界。它不检查模型是否 idle，不证明已登录、通过信任提示、出现在 `ListAgents` 或完成真实压缩。检查后仍要按下节工作流核对。

## 自动续跑

`open` / `resume` 为 Claude Code 2.1.332+ 加载 owner 状态目录中的 `stop-failure.json`；不修改全局配置。连接中断、超时、HTTP 5xx 和 overloaded 时以 30、60、120 秒退避续跑，每个 Claude session ID 在 10 分钟内最多 3 次。限流、鉴权、无效请求及内容错误不重试。透传的 Claude 参数中不能指定 `--settings`。

## 推荐主控工作流

1. 先对已信任目录执行 `& $pool --check open worker-a <dir>`，通过后执行不带 `--check` 的 `open`。
2. 用 `ListAgents` 确认同名新会话出现，核对目录与会话身份。开窗或控制通道应答不代表 Claude 已登录、通过信任检查或初始化完成；不能据此直接派任务。
3. 用 `SendMessage` 派发明确任务、收取结果或订阅结束通知，不把任务或敏感信息拼进启动命令。
4. 对 `clear` / `compact` / `close`，**先用 `ListAgents` 确认该受管会话 idle**；对发送输入的操作还须确认输入框为空、无等待权限 / 信任确认，且无人同时操作，再执行相应 `--check` 和真实命令。不要根据窗口标题、是否有输出或进程存在来推断空闲。
5. 检查真实响应：`compact` 发送原生 `/compact`，可能产生模型费用；空会话可能返回 `Not enough messages to compact`，不代表生成了真实摘要。`clear` 清掉活跃上下文，不代表删除历史文件。
6. 仅对工作已结束且不再需要的空闲会话执行 `close`，随后用 `ListAgents` 确认消失，并检查 `list` 不再列出目标。

```powershell
# 先确认 analyst 为受管 idle、输入框为空且无人操作；每次变更前均重新核对
& $pool --check compact analyst '保留目标、证据位置和未解决问题。'
& $pool compact analyst '保留目标、证据位置和未解决问题。'
# 再次确认 idle 后才清空
& $pool --check clear analyst
& $pool clear analyst
# 工作结束并再次确认 idle 后才关闭
& $pool --check close analyst
& $pool close analyst
```

`/clear` 后 record 的 launch UUID 可能不再是 Claude 当前 conversation；不要把 name-only resume 当作最新任务恢复。`clear` / `compact` 通过专属控制台输入缓冲区发送固定斜杠命令，不会清掉已有手输草稿；已有草稿可能使输入变成拼接后的普通 prompt。不要在有草稿、等待确认或有人同时操作时执行，也不要把任意输入框状态视为可安全发送。会话正在写文件、测试、等待权限 / 信任确认或处理其他任务时，不清空、压缩或关闭。如果本机跨会话通道未建立而 `ListAgents` 看不到目标，先解决发现问题，不凭标题猜测，也不跳过 idle gate。

## 状态与所有权边界

默认状态目录为 `$env:LOCALAPPDATA\merc`，每个会话记录为 `session-<lower-name>.json`。名称先转小写，再加固定前缀与扩展名，`CON`、`NUL` 或尾点名称不会直接成为 Windows 设备名或尾点文件名。

多个 agent 主控使用 `--owner <controller-id>`，放在所有命令前；只访问 `<state-dir>/owners/owner-<lower-owner>.state/`。owner 为首字符字母/数字的 1–64 个 ASCII 字母/数字/点/下划线/连字符；固定前后缀避免设备名/尾点别名。主控每次使用相同的唯一 owner，包括 `list`、`--check` 和 `resume`，不自动认领 legacy 或其他 owner；不带 owner 的命令仍只访问旧根。参见 [正式 Skill](../../skills/merc/SKILL.md) 和 [主控启动策略](../../README.md#主控归属与启动策略两平台通用)。这不是认证凭据或全机 UUID 锁，不能通过换 owner / state-dir 接管别人。

已经授权的无人值守 `open` / `resume` 显式透传 `-- --permission-mode bypassPermissions`；权限不会自动继承，CLI 不改变默认模式或全局配置。bypass 不扩大任务授权，不能绕过宿主拒绝。`--check` 不创建命名空间目录、不代表 model ready。当前 owner 修订的新增 Windows 分支尚未通过真实 Windows 验收；旧 resume / terminal 的验收数字不覆盖这一改动。

需要另选状态根时使用 `--state-dir`，后续 `list`、检查和变更必须始终指向同一目录：

```powershell
$state = Join-Path $env:LOCALAPPDATA 'merc-review'
& $pool --state-dir $state --check open reviewer .
& $pool --state-dir $state open reviewer .
& $pool --state-dir $state list
```

- supervisor 是新启动的 PowerShell 7.2+ 进程，并持有自己启动的 Claude 子进程；通过当前用户专用（`CurrentUserOnly`）的随机 named pipe 接收固定控制操作。可见终端宿主不作为受管进程或关闭目标。
- 入口以 `UseShellExecute=true` 启动默认或显式 terminal exe，`WorkingDirectory` 为目标工作目录；以逐项 `ArgumentList` 追加 host 命令，或在一个完整 marker 位置展开 wrapper 命令。不经 `cmd /c` 或 shell 文本拼接执行；任意 wrapper 的二次解释不在此保证内。Claude child 仍通过 `UseShellExecute=false` 和逐项 `ArgumentList` 启动。
- 新 Claude child 的进程环境仅移除继承的 `CLAUDE_CODE_CHILD_SESSION`，以免沿用主控的 transcript-disabled 子会话标记；其他环境仍沿用。只调整这次新进程的环境副本，不修改父进程、用户 / 系统环境变量、profile 或 Claude 配置。移除标记本身不能证明会话已就绪；第三轮曾记录多文件旧路径三个命名会话的 `ListAgents` interactive / idle，但不认证当前单文件路径；第二轮的匹配 transcript 元数据也仅为历史，不覆盖当前实现的保存、恢复 / 历史语义。每次新建会话仍须独立核对。
- launcher / wrapper 返回的 `Process` 可能立即退出或无元数据，它的 PID 只作为启动诊断，不能等同于 supervisor。真正所有权由记录中的 supervisor PID、启动时间、实际 pipe-server 身份及随机 token / 控制通道共同核对，不用窗口标题、名称或 launcher PID 单独认领。不终止 broker / wrapper / 终端宿主或其进程树来清理。`list` 是只读查询，不接管用户手开的同名会话。
- live / unverified 重名、身份或通道核对失败时明确拒绝；确认 closed 的旧记录可按恢复章节显式 resume。`open` 仍不覆盖 stale 记录，不猜测其他窗口或复用 PID。斜杠命令只发送给仍有受管 Claude 子进程的会话。
- 控制不依赖焦点，不用 `SendKeys` 或全局键盘注入，不按进程名批量结束进程；`close` 的范围仅为本工具保留的 Claude child 与 supervisor，不关闭 Windows Terminal 宿主、其他标签页或共享窗口。
- 变更命令用排他持有的 `FileStream` 文件锁串行化。Windows 的 `.lock` 文件可以保留，进程退出时操作系统自动释放锁；文件存在不代表锁仍被占用。不要套用 macOS 删除残留锁目录的操作，也不要手动删除锁文件；若报占用或不可访问，先核对仍在运行的命令及文件权限。
- 状态和随机通道用于当前用户下的所有权核对，不构成对同一用户恶意进程的安全隔离。不要修改 JSON、复制 token 或手工更换 PID 来接管会话。

## Windows 关闭行为

**`close` 是强制结束工具自己持有的 Claude 子进程，不保证优雅退出。** 它不发送 `WM_CLOSE`。只有工作已完成、无需保留运行状态，并经 `ListAgents` 确认 idle 后才能调用；非 idle 时绝不调用，`--check` 不能代替这个人工 / 主控核对。

1. runtime 在启动 Claude 前记录标准输入句柄；`close` / `--check close` 核对当前输入句柄仍与记录一致，且标准输入 / 输出 / 错误三种句柄都通过 `GetConsoleMode`。`GetConsoleProcessList` 中必须有 supervisor 与自己持有的 Claude child，且不得有其他附着进程。`clear` / `compact` 及其检查也使用这些核对。不以可见 HWND、窗口类或是否可见作为所有权身份；伪控制台的 HWND 不等于可见的 Windows Terminal 窗口。
2. 发现任何额外附着进程即拒绝，不终止新增进程。真实关闭先发出并 flush 成功应答，然后再次核对控制台及附着进程，并重新检查该请求的 deadline；`--check close` 只检查，不终止任何进程。
3. 只有检查通过后，才对 supervisor 保留的原始 child `Process` 实例调用 `Kill(false)`，不是按进程名寻找，也不递归杀进程树；最多等 child 退出 5 秒，随后 supervisor 自己退出。标签页 / 窗口是否随进程退出而关闭由终端宿主设置决定；工具不发送宿主关闭消息，不承诺整个 Windows Terminal 窗口消失。
4. 客户端收到应答后仍会核对 supervisor 的 PID 与启动时间，并独立 `WaitForExit` 最多 10 秒，确认退出后才删除会话记录；应答本身不是关闭成功的证据。

若应答后附着进程变化、deadline 已过期、其他复查失败或 child 未能退出，supervisor 可继续存活；客户端等不到退出时保留记录并报错，先核对受管会话及对应终端，不用删记录、关整窗或批量杀进程来强行收口。若已存在未知额外附着进程，它可能在 supervisor 退出后继续维持控制台，工具不会主动终止它，也不保证这种窗口消失。

Claude child 自己退出时，supervisor 随之自动结束，不保留可以继续输入 `close` 的 shell 或活 host。记录此时可能过期，应按下节检查，不能据名称认领其他窗口。 成功的 tool `close` 会删 record，后续恢复必须显式给 UUID 与准确目录；外部关窗留下且确认 closed 的 record 才支持按 name 恢复，legacy 缺 UUID 的除外。

## 更新、异常与卸载

计划更新时，先核对自己的受管会话及工作是否可结束；知悉强制终止语义后，只关闭明确可以结束的 idle 会话。不要为了更新自动终止仍需保留的成员，也不要在其启动中替换安装的单文件。正常更新只需要核对新来源、现有目标及需要保留的本地修改，再替换同一个 `merc.ps1`；不需要同步 `windows/` 或 DLL，复制安装也不会随来源 clone 的更新自动更新。

```powershell
Get-Item -LiteralPath $pool
& $pool help
```

从 clone 维护源码或运行验收时才需要 Git；这不是单文件运行的安装前提。替换完成后用同一路径重新运行 `help` 与适用的 `--check`，不要借机修改 PATH、profile 或全局配置。

`open` 先发送只检查的 ping 取得 supervisor 身份，先写完整的临时记录，再通过不覆盖目标的文件移动原子发布会话记录，再发送非检查 ping 确认接管。runtime 从 supervisor 脚本开始执行（profile 结束之后）计 30 秒接管租约；期限内未收到非检查 ping 确认接管时，退出并仅清理自己保留的 child 实例，不清其他附着进程，也不进入 shell 兜底。第二次 ping 失败时保留记录供核对，不把记录存在等同于接管成功；核对新窗口后再决定后续动作。

启动失败诊断暂存于本次私有 bootstrap 目录的 `startup-error.json`；诊断字段为版本、stage、error 和 supervisor 进程身份，不写 token 或 argv 字段。入口读取可用诊断并附加到报错后，清理本次临时启动文件；它不是长期保留的诊断日志，不能假设事后仍可读取。

`clear` / `compact` 遇到响应超时、断开或应答失败时，视为**结果未知**：保留状态，先检查目标会话是否已处理，不自动重试。客户端没收到成功应答不能证明输入没送达；重复执行可能清掉新上下文或重复触发有费用的压缩。

若脚本找不到、internal-host 拒绝或终端启动未确认，核对单个脚本的绝对路径、PowerShell 版本、私有 state、terminal path / args 和报错；不需要补回已删除的外置 runtime，也不通过复制个人 Claude 配置解决。wrapper 可能未承载 managed command，不能由 launcher 退出码或 PID 认定 supervisor 已启动。若报 stale，先核对对应窗口、进程及工作是否确已结束；证据不足时保留记录，不重复 `open`、不伪造身份、不结束同名进程。确认已无受管执行后，才由使用者检查并移除对应的单条过期记录。

卸载时按顺序处理：

1. 对默认及曾使用的自定义状态目录分别执行 `list`，用 `ListAgents` 核对受管会话均 idle，逐个检查并 `close`；不要批量杀进程或关闭其他窗口。
2. 复查列表、窗口和状态，确认没有仍需保留的执行及记录；不要靠删除状态目录代替关闭会话。
3. 检查安装的 `merc.ps1` 确为自己的副本且无待保留修改，记录已不再需要后，再删除这一个脚本与对应本工具状态目录。只有自己另行保留且不再需要的源码 clone 才需另行检查处理；不要卸载 terminal wrapper / PowerShell 或删除已存在的用户配置。

这些步骤不修改 PATH、profile 或 Claude 配置，不注销账号，不删除 Claude 历史，不关闭未受管窗口；本手册不自动执行安装或卸载。
