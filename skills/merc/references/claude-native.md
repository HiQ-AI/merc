# Claude Code native workflow & console lifecycle

Read this reference when running inside Claude Code (`ListAgents` / `SendMessage` available) or managing `--engine claude` workers (tmux on macOS/Linux, dedicated hidden console on Windows).

## Launch defaults

Use an already trusted project directory and the user's installed Claude configuration.

- **Explicitly authorized unattended work:** pass `--permission-mode bypassPermissions` after `--` on both `open` and `resume`. Never rely on inherited/default permissions. This reduces prompts; it does not authorize extra tasks, destructive actions, notifications, or external publishing. Never use a child worker to bypass a host denial or user permission decision. If bypass authorization is absent or blocked, use an authorized supervised mode or report blocked.
- **Context compaction:** `open` and `resume` add `--autocompact 472k` by default. Override after `--` only when requested (e.g. `-- --autocompact 300k`). A running worker picks up a change only after close + resume while idle.
- **Model & effort:** uses local Claude model settings and defaults to `--effort medium`. Override after `--` (e.g. `-- --effort low` or `-- --model opus`). Launch flags are not saved by `merc`; record non-secret choices in your handoff and repeat them on `resume`.
- **Reserved Claude flags:** `-n`/`--name`, `-p`/`--print`, `--bg`/`--background`, `-r`/`-c`/`--resume`/`--continue`/`--session-id`/`--fork-session`, `--settings`.

macOS:

```bash
merc --owner <controller-id> open <unique-worker-name> <trusted-project-dir> -- --permission-mode bypassPermissions
```

Attach visually with `tmux -L merc attach -t <name>` (`Ctrl-b` then `d` to detach). Stop on a legacy iTerm record: close its tab manually and remove that record; it is not a tmux session.

Windows (native PowerShell 7.2+, not Bash/WSL):

```powershell
& <installed-merc.ps1> --owner <controller-id> --check open <unique-worker-name> <trusted-project-dir> -- --permission-mode bypassPermissions
```

Then rerun without `--check`. The dedicated console starts hidden; toggle visibility with `view <name>`. `--check` validates prerequisites only, not login/readiness/input box state.

## Readiness and dispatch

- `Opened`/`Resumed` proves launch only, not login, trust, initialization, readiness, or model idleness.
- Confirm the exact worker in `ListAgents` by fresh name and identity. If unavailable, blocked on a prompt, or ambiguous, report the blocker; never send a task to a lookalike.
- Send one brief with `SendMessage` (`notify_when_idle: true`): goal, expected result, existing evidence, and authorized scope. Keep writers separate. Keep secrets out of messages, launch args, and compact instructions.
- Review the relevant change and evidence once. Ignore duplicate or stale notices.

## Liveness: notices, death watcher, and reconciliation

Claude workers opened/resumed by `merc` install a session-only `StopFailure` hook that retries recognized disconnects/timeouts, HTTP 5xx, or overload with 30s, 60s, and 120s delays (max 3 attempts per Claude session ID in a rolling 10-minute window). Rate limits, auth, invalid requests, and content errors do not retry. Do not send duplicate continuations while a retry is pending.

1. **Subscribe on every dispatch (`notify_when_idle: true`).**
   - Notices arrive only **between** controller turns.
   - A closed/killed worker is also reported as "idle now"—always reconcile before recovery or cleanup.
2. **Watch for death during long controller turns** (or different permission classes). Do NOT loop over `merc list` (it takes the owner lock):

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

   Treat failed or malformed `claude agents --json` output as unknown, not death. Windows uses the same loop in PowerShell (`ConvertFrom-Json`, check `$LASTEXITCODE`). Stop the watcher before intentionally closing the worker.
3. **Reconcile native discovery with `merc --owner <controller-id> list`:**

   | Native session | `merc STATE` | Meaning | Next step |
   | --- | --- | --- | --- |
   | busy | `open` | Still working | Wait; renew subscription only if none remains |
   | idle | `open` | Stopped, alive | Collect result; dispatch remaining work or close |
   | absent | `closed` | Terminal closed or process died | Recover if work remains |
   | absent | `exited` / `open` | Claude ended, terminal remains | Inspect terminal, record UUID/dir/args, close, then resume with explicit UUID & dir |
   | any | `unverified` | Not inspectable | Do not mutate; report blocker |

4. **Recover deliberately:** resume with the same owner, name, directory, and recorded launch args. Confirm natively, then brief it to re-check working tree/artifacts before repeating side-effecting steps. If it dies again for the same reason, stop and report.
5. **Track UUID after `/clear`:** read current `sessionId` from `claude agents --json` (exact name match) while alive and record it; name-only resume reopens the launch conversation, not necessarily work created after `/clear`.

## Resume, clear, compact, and close

- Prefer name-only resume within the same owner namespace:
  `merc --owner <controller-id> resume <unique-worker-name> -- --permission-mode bypassPermissions`
- Explicit UUIDs can adopt unrecorded conversations—use them only for your own recorded conversation or explicit user authorization. Never scan unrelated transcripts.
- Before `clear`, `compact`, or `close`, recheck **both ownership and native idle state**. For `clear`/`compact`, confirm the input box is empty and no modal is pending (a slash command can concatenate with a draft).
- `compact` may incur model cost:
  `merc --owner <controller-id> compact <unique-worker-name> 'Retain goal, evidence paths, unresolved issues and next action.'`
- `close` deletes the name record (capture UUID/dir/args first if recovery may be needed). Windows force-terminates the owned Claude child; macOS kills only the recorded tmux session. Never substitute `kill`, `pkill`, or deleting state/lock files for a refusal.
- Use `merc --owner <id> stop <name>` to send `Escape` + `C-c` to an active Claude pane without closing the session.
