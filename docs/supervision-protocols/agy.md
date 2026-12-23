Mode: Antigravity CLI (agy) background-notify supervision.

When this session owns supervision and away mode is not active:
1. Drain first with `bin/fm-wake-drain.sh`.
   After handling all emitted wakes and reconciling open decisions and unread status lines, run the exact `--ack-through` command printed as `WAKE_ACK_REQUIRED`; until then the work remains durable for idempotent re-handling after interruption.
2. Source `__FM_X_MODE_ENV__` first when Relay is active.
3. First cycle: arm with agy's tracked background command tool, as its own call:

   `run_command` with `WaitMsBeforeAsync: 500` (leave `IsDaemon` false/omitted and `NotificationTimeoutSeconds` omitted) on:
   `[ -f __FM_X_MODE_ENV_SH__ ] && . __FM_X_MODE_ENV_SH__; exec __FM_AGY_ARM__`

4. Trust only the arm's one-line status.
5. `watcher: started ...` or `watcher: attached ...` means a live cycle exists.
   On attach, the background task follows verified identity-matched successors instead of exiting when the first cycle ends.
6. Failure or missing cycle only: `watcher: FAILED ...` means supervision is down; fix and re-arm.
7. After a successful start or attach status (when `run_command` returns the background task id), end the turn with no further tool calls.
   The background arm remains the live wait until it returns an actionable wake or failure; do not poll it with `manage_task` and do not set a `schedule` timer.
8. Waiting is silent.
9. Never use shell `&` for firstmate supervision.
10. Never bundle the arm onto another command.
    A shell `&`, a truncating pipe, or bundling is denied automatically by the PreToolUse seatbelt (`bin/fm-arm-pretool-check.sh --agy`) registered in `.agents/hooks.json`.

agy delivers a `<SYSTEM_MESSAGE>` background-task-completed notification when the background arm exits.
When you receive that completion notification for the arm:
1. Run `bin/fm-wake-drain.sh` first.
2. Read the arm output carried in the notification for the reason line.
3. Handle `signal`, `stale`, `check`, or `heartbeat` using the harness-neutral contract in `AGENTS.md`.
4. Ordinary wake: re-arm the next cycle with the same background `__FM_AGY_ARM__` `run_command` call if the home still needs supervision, as `bin/fm-supervision-lib.sh` defines it.
5. Do not invent a wake from an attach-status line alone.
   Drain the queue and act only on real wake records, the drain's `OPEN DECISIONS` and `UNREAD STATUS` entries, or a real watcher reason line.
   Re-arm attaches to an existing healthy cycle when one is already present and follows its verified successor chain.
   See [`watcher-continuity.md`](../watcher-continuity.md) for the arm-layer successor and clean-close failure contract.

The primary project Stop hook in `.agents/hooks.json` runs `bin/fm-turnend-guard-agy.sh` as a backstop, not the normal wake path.
[`turnend-guard.md`](../turnend-guard.md) owns its single-continuation loop guard (`continuationActive`) and termination-reason filtering.
After any forced continuation, arm the watcher with the background protocol above.

Interactive TUI sessions are the supported agy primary and secondmate surface.
Do not run primary firstmate in one-shot `agy --print` mode.
