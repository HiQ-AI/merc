---
name: merc
description: Manage local Claude Code CLI, Codex CLI and Gemini CLI workers with merc. Use whenever the user mentions merc, asks to open/resume/compact/clear/stop/close local terminal agents, or needs additional CLI sessions for delegation. Enforce controller ownership, explicit authorized unattended permissions, readiness checks, and safe cleanup. Not for Desktop session management, API agents, remote hosts, or changing global Claude/Codex/Gemini settings.
compatibility: macOS / Linux with tmux, jq and Bash, or Windows 11 with PowerShell 7.2+; installed merc, Claude Code 2.1.332+ (default engine), Codex CLI (--engine codex), and/or Gemini CLI (--engine gemini); supports both native ListAgents/SendMessage (Claude) and external-controller merc send/wait/tail/stop/top/stats/msg workflows.
---

# merc

Use the installed CLI to manage local terminal workers. A skill teaches the workflow; it does not replace the executable or grant permissions. Do not substitute Desktop sessions, arbitrary terminal keystrokes, background/print-mode agents, or a new orchestration service.

Two controller paths are supported:

1. **Inside Claude Code (native `ListAgents` / `SendMessage` available):** use native discovery, task dispatch and completion notifications.
2. **External / cross-framework controllers (Codex, Cursor, Antigravity, scripts without `SendMessage`):** launch with `--owner <id> --controller <lead>`, dispatch with `merc --owner <id> send`, read output with `merc --owner <id> read`, and receive mid-turn `msg ask`/`post` plus worker stops through `merc --owner <id> msg watch` (or `merc --owner <id> wait`).

## Establish this controller's ownership

1. Check the installed command and help. macOS: `command -v merc` and `merc --help`. Windows: resolve the known installed `merc.ps1` path and invoke its `help`. Do not assume a release asset, installation path, alias or wrapper exists. If help has no `--owner`, stop management and report that the CLI must be updated; do not silently fall back to unscoped commands.
2. Choose one fresh, stable controller ID for this controlling conversation. Prefer its actual session UUID if the host exposes it; otherwise generate a UUID once (`uuidgen` on macOS, `[guid]::NewGuid().ToString('D')` on Windows). Save the ID in this task's handoff/checkpoint, together with owned worker names, Claude UUIDs, directories and explicitly selected launch arguments. Keep it across compaction/resume; do not generate a new owner on every command or copy one from another controller.
3. Pass `--owner <controller-id>` before **every** command, including `list`, `resume`, `compact`, `clear` and `close`. Arguments belong on the command line, not in request-specific environment variables. Owner IDs are case-insensitive, non-secret labels; they are not credentials or authorization tokens.
4. `merc --owner <controller-id> list` lists only this namespace. An empty list means no workers recorded for this owner, not a reason to inspect or claim someone else's namespace. Unscoped legacy records are not automatically yours. Do not move/edit state files, drop the owner flag, guess another owner ID or reuse another controller's UUID to bypass a rejection.
5. `ListAgents` being able to see a worker, or showing it idle, is not evidence you own it. Only dispatch work to workers you created for this controller or that the user explicitly assigned. An assignment of a foreign/legacy worker permits only the stated work, not automatic lifecycle takeover. Do not mutate its lifecycle until a separately authorized handoff establishes ownership.

The CLI separates state by owner to prevent accidental cross-controller management, not to protect against a malicious process running as the same OS user. Globally distinguish worker names as well: use a short random fragment of the owner plus role/sequence, within the CLI's 64-character limit. Different namespaces do not make same-name workers unambiguous to `SendMessage`.

## Launch policy

Use an already trusted project directory and the user's installed Claude or Codex configuration. Do not read/copy credentials, change global settings (`~/.claude/settings.json` or `~/.codex/config.toml`), auto-approve workspace trust or weaken PowerShell execution policy.

### Selecting the engine (`--engine claude|codex|gemini`)

- **Claude (default, `--engine claude`):** tmux-hosted interactive Claude Code CLI session (Windows: dedicated hidden console) with session-only `Stop` and `StopFailure` retry hooks.
- **Codex (`--engine codex`):** detached turn runner invoking `codex exec --json` (first turn) and `codex exec resume --json` (subsequent turns), writing compatible `turn-<name>.json` and appending `turns-<name>.jsonl` history.
- **Gemini (`--engine gemini`):** detached turn runner invoking `gemini --output-format stream-json` (first turn) and `gemini --resume <id> --output-format stream-json` (subsequent turns), writing the same turn/history contract.
- **Shared detached-engine features:** `list` appends an `ENGINE` column and reports `running` while a turn is in flight; `tail <name> [-n N] [-f]` streams live progress; `stop <name>` interrupts the active turn while preserving the session ID; transient network/5xx errors auto-retry (`MERC_RETRY_DELAYS`, default `"30 60 120"`). `compact` is Claude-only. On `resume`, the recorded engine is reused if `--engine` is omitted.
- **Flexible flags & presets:** on `open`/`resume`, `--engine`, `--controller`, `--dir`, `--preset`, and `--worktree` (`open` only) may appear in any order before `--`. Manage reusable presets with `merc preset set|list|show|rm` (stored in `${MERC_CONFIG_DIR:-$HOME/.config/merc}/presets.json` or `%APPDATA%\merc\presets.json`).
- **Git worktrees:** pass `--worktree <branch>` on `open` to isolate a worker in its own worktree (metadata stored in `worktree-<name>.json`); pass `--cleanup-worktree` on `close` to remove it only when clean.
- **Codex sandbox & `merc msg`:** under `--sandbox workspace-write`, pass `--add-dir "$HOME/.local/state/merc"` (macOS/Linux) or `--add-dir "$env:LOCALAPPDATA\merc"` (Windows) so the worker can append to `messages.jsonl`. `merc` translates `--sandbox` / `--add-dir` into `-c sandbox_mode=...` and `-c sandbox_workspace_write.writable_roots=[...]` on `codex exec resume` (stripping unsupported `--color` and `--approve-for-me`). For explicitly authorized unattended runs, `--dangerously-bypass-approvals-and-sandbox` may be passed after `--`.
- **Reserved flags:** Codex (`--json`, `-o`/`--output-last-message`, `-C`/`--cd`, `--ephemeral`); Gemini (`--output-format`, `-o`, `-p`/`--prompt`, `-r`/`--resume`).

macOS Codex example (with preset + worktree + flexible flags):

```bash
merc preset set codex-dev --engine codex -- --sandbox workspace-write --add-dir "$HOME/.local/state/merc"
merc --owner <controller-id> open <unique-worker-name> --preset codex-dev --controller lead --worktree feat/my-task --dir <repo-dir>
```

### Observability & multi-worker watch

- `merc --owner <id> msg watch --for lead --all [--since-now]` monitors the message board and every active worker in the owner namespace without listing `--worker` flags manually.
- `merc --owner <id> top [--once] [--interval SEC] [--all-owners]` renders a zero-token terminal dashboard showing worker status, git branch/dirty count, pending `msg ask` items, and recent messages (interactive keys: `q` quit, `r` refresh, `a` reply latest ask).
- `merc --owner <id> stats [--json] [--all-owners]` summarizes turns, errors, retries, token usage (`input`/`cached`/`output`), and total duration per worker.

### Claude unattended launch defaults

For **explicitly authorized unattended work**, including this user's requested bypass-enabled merc workers, pass `--permission-mode bypassPermissions` after `--` on both `open` and `resume`. Do not rely on inherited/default permissions. This reduces permission prompts; it does not authorize extra tasks, destructive actions, notifications or external publishing. Never use a child worker to do something denied by the current host or a user's permission decision. If authorization for bypass is absent or the host blocks it, use the authorized mode with human supervision, or report the unattended launch blocked; do not silently downgrade and claim success.

`open` and `resume` add `--autocompact 472k` by default, so workers auto-compact at a 472k-token context window; pass `--autocompact <value>` after `--` only to override it. It is a launch flag: a worker already running picks it up only after it is closed and resumed, so switch running workers when they are idle, not mid-task.

`open` and `resume` use the local Claude model settings and default to `--effort medium`. Override either option after `--` when requested, for example `-- --effort low` or `-- --model opus`. Launch arguments are not saved/replayed by merc; retain non-secret selections in the handoff and repeat them on resume.

macOS example (replace placeholders with this controller's actual values):

```bash
merc --owner <controller-id> open <unique-worker-name> <trusted-project-dir> -- --permission-mode bypassPermissions
```

On macOS, call `merc` directly, including with `--controller` in a UTF-8 locale. It starts tmux and the worker with a clean base environment, and the worker's login shell loads the user's settings. To inspect the detached session, run `tmux -L merc attach -t <name>`; detach with `Ctrl-b` then `d`. Stop on a legacy iTerm record: close its tab manually and remove that record; it is not a tmux session.

Windows example, using the confirmed installed script path:

```powershell
& <installed-merc.ps1> --owner <controller-id> --check open <unique-worker-name> <trusted-project-dir> -- --permission-mode bypassPermissions
```

Then run the same Windows command without `--check` to launch. The default dedicated console starts hidden. Use `& <installed-merc.ps1> --owner <controller-id> view <name>` to show it and run the same command to hide it again. Use native PowerShell, not Bash/WSL. `--check` is Windows-only and checks prerequisites; it does not prove Claude is ready, an input box is empty, or a terminal wrapper behaves as intended.

## Readiness and dispatch

- An `Opened`/`Resumed` response proves only what the CLI reports about launch, not login, trust, initialization, readiness or model idleness.
- Confirm the exact worker in `ListAgents`, disambiguating by the fresh name and actual identity. If unavailable, blocked on a native prompt, or ambiguous, report the blocker; do not send a task to a lookalike or guess readiness from terminal output. Use bounded startup checks rather than an endless polling loop.
- Send one brief with `SendMessage`: goal, expected result, existing evidence and authorized scope. Keep writers separate. Keep secrets out of messages, launch arguments and compact instructions. Let the owner resolve routine problems.
- Review the relevant change and evidence once for defects, scope creep, unnecessary design or testing. Reuse evidence for unchanged behavior. Return concrete gaps to the owner. Intervene only for conflicting evidence, decisions or blockers the owner cannot resolve. Preserve required checks and authorization boundaries for commits, publication and merges.
- Ignore duplicate or stale notices without further action or reporting. While waiting, work only on other agreed tasks. If none remain actionable, wait for the completion signal. Stop when the agreed result is delivered.

## Owner-scoped messages

When `SendMessage` is unavailable, launch with `--owner ID --controller LEAD`. Workers use `merc --owner ID msg post --from W --to LEAD "progress"` or `msg ask --from W --to LEAD "question"` and still finish with a final reply. On Windows use the installed PowerShell script. Keep secrets out of the plaintext board.

Run `merc --owner ID msg watch --for LEAD --after SEQ --worker W:TURN` (repeat `--worker` as needed). Advance the bus cursor from `messages[].seq` and each worker cursor separately from `events[].seq`. Answer an ask with `merc --owner ID msg reply --from LEAD --to-msg ID_OF_ASK "decision"`. Timeout exits 124. Use `msg inbox --for LEAD --after SEQ` or `msg log --limit 20` to catch up. A message is not proof of ownership or readiness.

## Liveness: notice when a worker stops or dies

Workers opened or resumed by merc on macOS and Windows automatically continue after recognized disconnects/timeouts, HTTP 5xx or overload. The session-only `StopFailure` hook uses 30s, 60s and 120s delays and allows at most three attempts per Claude session ID in a rolling ten-minute window. Rate limits, authentication, invalid requests and content errors do not retry. Do not send a duplicate continuation while a retry is pending.

Use the native notice first. Add a background watcher only when the native notice cannot reach this controller in time. Do not build a polling loop that sends messages.

1. **Subscribe on every dispatch.** Send each brief with `SendMessage` `notify_when_idle: true`, or send a subscription with no message. Each subscription delivers one notice. Renew only for outstanding work that lacks an active completion signal. Subscriptions work only from a main conversation and only for sessions on this machine. A notice is delivered only when the worker runs in the same permission class as this controller; otherwise it is only logged.
   - **Notices arrive only between this controller's turns.** After dispatching, end the turn or finish independent work; while this controller is in a turn, no notice is shown, even an old one.
   - **A worker whose terminal was closed or whose process was killed is also reported as "idle now".** The notice does not distinguish a finished worker from a dead one, and it does not mean the task succeeded. Reconcile before recovery or lifecycle changes (step 3).
2. **Watch for death during long controller turns.** Use a watcher when this controller must stay in one long turn while a worker runs, or when a worker runs in a different permission class. A host background command's exit wakes the controller even mid-turn. Only for affected workers without a reliable completion signal, start a watcher after native discovery (for example Bash `run_in_background`). It exits when the exact worker name leaves the native session list:

   ```bash
   W='<unique-worker-name>'
   while :; do
     if out=$(claude agents --json 2>/dev/null) && [[ $out == '['* ]]; then
       grep -Fq "\"$W\"" <<< "$out" || break
     fi
     sleep 20
   done
   echo "$W is no longer an active Claude session"
   ```

   The loop uses the native session list, so it also catches a killed process. Treat a failed or malformed `claude agents --json` result as unknown, not as death. Windows uses the same loop in PowerShell (`ConvertFrom-Json`, check `$LASTEXITCODE`). Do not loop over `merc list`, because each call takes this owner's state lock. Stop the watcher before intentionally closing the worker, and stop it when the work ends.
3. **Reconcile before recovery or lifecycle changes.** If work may have been interrupted or you need to manage a worker, verify its identity and state. Compare `ListAgents` (or `claude agents --json`) with `merc --owner <controller-id> list`:

   | Native session | merc STATE | Meaning | Next step |
   |---|---|---|---|
   | busy | open | Still working | Wait; renew only if no completion signal remains |
   | idle | open | Stopped, alive | Use the existing result; dispatch only outstanding work or close when no longer needed |
   | absent | closed | Terminal closed or process died, even if the notice said "idle" | Recover if work remains |
   | absent | exited / open | Claude ended but the terminal remains | Inspect the terminal, record UUID/dir/args, close, then resume with the explicit UUID and dir |
   | any | unverified | Not inspectable | Do not mutate; report the blocker |

4. **Recover deliberately.** Resume with the same owner, name, directory and recorded launch arguments, including bypass when it was authorized. Confirm the worker natively, then send a brief saying it was restarted. That brief tells it to re-check its working tree and artifacts before repeating any step with side effects. Re-subscribe and restart the watcher. If the worker dies again for the same reason, stop and report the cause; do not keep respawning it.
5. **Keep the current conversation ID.** After any `/clear`, read the worker's current `sessionId` from `claude agents --json` (matched by its exact name) while it is alive, and record it in the handoff. Name-only resume reopens only the launch conversation; resuming the recorded current ID is resuming your own conversation.

## Resume without taking over another conversation

Prefer name-only recovery within this controller's owner namespace:

```bash
merc --owner <controller-id> resume <unique-worker-name> -- --permission-mode bypassPermissions
```

Before resuming, confirm the previous terminal/process is closed and no instance of that Claude conversation is active in native discovery. Reuse the recorded original project directory. A list state of `closed` is not proof that the conversation was not independently reopened elsewhere. Windows additionally refuses live/conflicting/unverified supervisor identities.

An explicit UUID can adopt an unrecorded conversation, so use it only for your own recorded conversation or one the user explicitly authorized you to recover. Do not scan unrelated transcripts to find a usable UUID. Never use another owner/name or a copied transcript to evade an active/stale-record refusal. The CLI's duplicate protection is not a machine-wide lock across owners or external terminals.

`close` deletes the name record. Capture the Claude UUID, directory and selected launch arguments first if later recovery is needed. `/clear` can change the active conversation UUID; the record still describes the launch conversation, not necessarily the latest work. Do not claim name-only resume preserves work created after clear; confirm the current UUID through the host/user before recovery.

## Clear, compact and close

Before each mutation, recheck **both ownership and native idle state**. A session waiting for permissions, trust or a decision is not available for cleanup. Do not interrupt a writer/test process or act while another person/controller is operating the worker. Idle is a snapshot, not a lock.

For `clear` / `compact`, also confirm the input box is empty and no modal/confirmation is pending. If the host cannot verify that, do not send the command: a slash command can concatenate with a human draft and submit it as a real prompt. Never clear a draft with keystrokes merely to make the operation possible.

```bash
merc --owner <controller-id> compact <unique-worker-name> 'Retain the goal, evidence paths, unresolved issues and next action.'
```

`compact` may incur model costs. A submitted command is not proof a summary was produced; an empty conversation can report insufficient messages. Use `clear` only when discarding the active context is intended, not as routine maintenance. Neither command proves history deletion.

```bash
merc --owner <controller-id> close <unique-worker-name>
```

Close only finished, no-longer-needed owned workers. Windows close force-terminates the owned Claude child; macOS closes only the recorded tmux session. Never replace refusal with `kill`, `pkill`, process-tree termination or closing the whole terminal application. On ambiguous send/close failure, inspect the result before retrying; do not delete a record/lock to obtain apparent success. Confirm closure in the scoped CLI list and native discovery.

## Controller-to-controller bus (`merc bus`)

Keep `merc msg` (with `--owner`) strictly for private controller ↔ worker traffic. Use `merc bus` (no `--owner`) to discover and message other controllers on this machine across separate projects or hosts (Antigravity cross-project sessions, Claude Code, Codex, Cursor):

```bash
merc bus register <peer-name> --project <dir> --role "<responsibility>" --host <host>
merc bus peers [--json]
merc bus watch --for <peer-name> --after 0          # marks peer online while running
merc bus post --from <me> --to <peer> "update"
merc bus ask --from <me> --to <peer> --timeout 300 "question"
merc bus reply --from <me> --to-msg <id> "answer"
```

## Design trade-offs

- **No free-form worker Swarm:** Do not wire workers to chat freely with each other. Unguarded peer chat causes ping-pong loops, silent contract drift, and fragmented debugging; soft skill-level cautions ("use sparingly") do not reliably hold. Keep worker messages hub-and-spoke via `merc msg`, and route cross-project handoffs between controllers on `merc bus`.
- **No thin-shell LLM wrapper subagent:** Call `merc` directly from the controller. Live benchmarking showed ~30.5K tokens/step (~275K–550K+ tokens per clean round-trip, 2.32M on retry loop), +25s overhead, and rule violations under retries.

## Report the result

Keep worker identifiers, launch details and routine progress internal unless requested. Distinguish dispatch from completion. Report material deliveries, major blockers or decisions requiring the user. Never report another controller’s idle workers as available capacity.
