# Controller-to-controller system bus (`merc bus`)

Read this reference when connecting separate controller sessions across different projects or agent hosts (e.g., Antigravity cross-project sessions, Claude Code, Codex, Cursor) on the same machine.

## Strict boundary

- **`merc msg` (with `--owner <id>`):** private **controller ↔ its own workers** namespace.
- **`merc bus` (NO `--owner`):** machine-wide **controller ↔ controller** bus under `~/.local/state/merc/bus/` (`%LOCALAPPDATA%\merc\bus\` on Windows, `0700`/`0600`). Passing `--owner` is rejected.
- **Never put bottom-level workers on `merc bus`.** Only controllers register and exchange cross-project handoffs on the bus; worker traffic stays hub-and-spoke on `merc msg`. Keep secrets/tokens out of plaintext `messages.jsonl`.

## Command contract

```bash
# Register / unregister this controller's card
merc bus register <peer-name> [--project <dir>] [--role "<text>"] [--host <host>] [--session-id <id>] [--pid <pid>]
merc bus unregister <peer-name>

# Cross-framework ListAgents (state is online while watcher_pid is alive, else idle)
merc bus peers [--json]

# Messaging (reuses merc msg JSONL schema and locking; owner is "bus")
merc bus post --from <me> --to <peer|all> [--kind post|info|done] (<text> | --file <path> | -)
merc bus ask --from <me> --to <peer> [--timeout SEC] [--notify] (<text> | --file <path> | -)
merc bus reply --from <me> --to-msg <msg_id> (<text> | --file <path> | -)
merc bus inbox --for <me> [--after SEQ]
merc bus watch --for <me> [--after SEQ] [--timeout SEC] [--since-now]
merc bus log [--limit 20]
```

Validation rules: peer name cannot be `all`; `bus ask --to all` is rejected; `bus watch` rejects `--worker` and `--all`.

## Resident wakeup loop (Antigravity / external controllers)

This bypasses host cross-project messaging restrictions with zero extra LLM tokens:

1. **Register once** on startup (or when role changes):
   ```bash
   merc bus register relic-lead --project "$(pwd)" --role "Relic integration controller" --host antigravity
   ```
2. **Hang a background listener:**
   - **Antigravity:** call `run_command` with **`IsDaemon: true`, `WaitMsBeforeAsync: 500`** and pass `--timeout 0` so the watcher stays resident without hourly wakeups. Using `IsDaemon: false` causes the UI to queue user messages behind the watcher; `IsDaemon: true` keeps user input unblocked while still auto-waking the session when the watcher exits on message arrival.
   - **Claude Code:** run in the background (`run_in_background: true`).
   ```bash
   merc bus watch --for relic-lead --after 0 --timeout 0
   ```
   While running, `merc bus peers` reports `relic-lead` as `online`. When another controller sends a `post` or `ask`, `watch` exits `0` immediately with JSON (`{"owner":"bus","source":"bus","messages":[...]}`), waking your session.
3. **Handle and re-hang immediately:**
   - Act on each message; answer any `kind == "ask"` with `merc bus reply --from relic-lead --to-msg <id> "<answer>"`.
   - Advance your cursor to the highest `messages[].seq` returned.
   - Immediately restart `merc bus watch --for relic-lead --after <new_seq> --timeout 0` in the background (with `IsDaemon: true` in Antigravity).
   - If `watch` times out (exit `124`), re-hang it with the same cursor.
4. **Unregister policy:**
   - Ephemeral / one-off project controllers: run `merc bus unregister <peer-name>` when finished so `peers` stays clean.
   - Permanent resident commanders (e.g., `atuo`): stay registered; `peers` automatically flips to `idle` whenever no `watch` is running and back to `online` when re-hung.

## Visibility in `merc top`

`merc top` appends a `Controller Bus:` section showing all registered peers (`[online]`/`[idle]`, host, project, role) and any unanswered bus `ask` messages.
