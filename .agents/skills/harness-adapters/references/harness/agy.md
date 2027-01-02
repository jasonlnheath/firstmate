# Antigravity CLI

Antigravity's `agy` TUI, verified end to end as a crewmate/scout adapter on 2026-09-10 (`agy 1.2.0` Linux) and as a primary/secondmate adapter on 2026-12-23 (`agy 1.5.28` Linux and `agy 1.6.3` macOS darwin).
Verified for crewmate, scout, and local secondmate work; `../../../../../docs/supervision-protocols/agy.md` owns its background-notify wake protocol.
Remote secondmate launches are supported, but no live remote run is recorded.
`../../../../../docs/verification/agy.md` owns how every fact below was established and what is still unproven.

## Operating facts

| Fact | Value |
|---|---|
| Binary | Absolute `agy` from `PATH`, refused if absent; a Go-compiled single binary, so the live process name is exactly `agy` with `argv[0]=agy`. |
| Launch | `agy [--no-server] --prompt-interactive "<brief>" --model <id> --effort <level> --dangerously-skip-permissions`, with the resolved absolute binary; the brief auto-submits with no extra Enter. For `--secondmate` on `agy 1.6.3+` (when `agy --help` advertises `--no-server`), `bin/fm-spawn.sh` passes `--no-server` so the secondmate runs an embedded language server instead of attaching to a shared `agy server` daemon. The spawn pre-registers the worktree or seeded secondmate home in agy's trust store first, then waits for a busy turn (answering the folder-trust dialog if it renders anyway) before reporting success. |
| Busy state | No per-task worker busy hook, so nothing is armed and no record is seeded; on Herdr the native `working` status classifies busy, and everywhere else the `agy-regex` rendered-tail fallback in `../../../../../bin/fm-busy-lib.sh` does. |
| Rendered tail | Busy status row carries `esc to cancel` on the left; the idle row shows `? for shortcuts` instead. The `Generating...` word beside the braille spinner is free-floating output and is not a signal. |
| Turn end | Workers report completion through the worker status protocol and Herdr native `idle`. Primaries and secondmates run the tracked `Stop` turn-end guard (`../../../../../bin/fm-turnend-guard-agy.sh`) registered in `.agents/hooks.json`. |
| Exit | `/quit`, one Enter; the process exits. |
| Interrupt | Single `Escape`, which prints the Interrupted row and leaves an idle composer with no repollution, so no clear key follows. |
| Skill | No verified slash-skill form; use natural language. |
| Autonomy | `--dangerously-skip-permissions` auto-approves tool calls for the run. |
| Marker | None promoted; `agy 1.5.28+` exports `ANTIGRAVITY_AGENT=1` and `ANTIGRAVITY_CONVERSATION_ID` to tool subprocesses (and `ANTIGRAVITY_CONVERSATION_ID` to hooks), but detection stays on anchored `agy` ancestry so an inherited variable never misidentifies a child worker. |
| Resume | `--continue` and `--conversation` exist but carry no verified pane-resume contract; use deterministic relaunch. |
| Model | `--model <id>` with the bare catalog id from `agy models` (for example `gemini-4-neon-medium`); `bin/fm-spawn.sh` refuses a requested id a reachable listing omits. The listing is a remote fetch, so the probe runs stdin-detached under the shared hard bound and an unreachable or hung listing launches unvalidated with a notice. |
| Effort | `--effort low\|medium\|high`; `xhigh` and `max` stay in task metadata under the record-and-omit contract. On `agy 1.6.3`, passing an `--effort` that conflicts with a suffixed model id (such as `--model gemini-4-neon-medium --effort low`) exits 1, so match the effort to the suffixed model id or omit `--effort`. |
| Composer | Borderless bare `>` row, which the shared classifier reads as `unknown` under the dead-shell rule, never `empty`; steering confirms delivery through native agent-state and the delivery footer instead, the cursor precedent. |

## Trust, and where the decision persists

Every fresh worktree or seeded secondmate home is a path agy has never seen, so an unregistered launch stops on `Do you trust the contents of this project?` with the safe choice `Yes, I trust this folder` preselected, and an unanswered dialog sends the turn into agy's scratch directory (and skips workspace `.agents/hooks.json`) instead of the target directory.
There is no launch flag that suppresses the dialog, but agy honours a `trustedWorkspaces` entry in the captain's own `~/.gemini/antigravity-cli/settings.json` written ahead of launch (verified live on Linux 1.2.0 and macOS 1.6.3), so `../../../../../bin/fm-spawn.sh` pre-registers the worktree or seeded secondmate home through `../../../../../bin/fm-agy-trust.sh` (`<worktree> <project>` or `--secondmate-home <home> <id>`) before launch, the claude shape: the helper refuses anything outside its structural scope, records both the logical pane path and its resolved form because agy compares the logical cwd, and preserves every other key in the store.
The post-launch readiness gate is the backstop: it answers a dialog that renders anyway with a single Enter, then requires a busy verdict (Herdr's native `working` status or the pinned `esc to cancel` row) before the spawn reports success, and on a path that was not pre-registered it never counts a busy verdict as ready until the dialog has been answered, because Herdr's native verdict can precede the dialog.
A pane whose brief cannot be confirmed to run in the workspace fails the spawn, records the failure in the task status, and closes the endpoint.
Never steer into a pane still showing the dialog; a spawn that reported success has already cleared it.

## Credential precondition

A verified agy worker or secondmate ran under a signed-in Google account with no key export and no dialog.
The unauthenticated failure mode was not observed, so treat any auth prompt or refusal as a credential blocker under `../../../../../AGENTS.md` section 9, fix the environment, and retire the endpoint rather than typing into it.

## Detection

Detected by ancestry alone: `../../../../../bin/fm-harness.sh` matches the anchored process name `agy`, never `*agy*`.
No environment marker is promoted: `AGENT=1` is inherited launcher state, and `ANTIGRAVITY_AGENT=1` (introduced in later builds) is not promoted either so a child worker spawned from an agy secondmate cannot inherit an agy identity.
A structural agy ancestor outranks a retained `CLAUDECODE` marker, and `../../../../../bin/fm-session-lock-lib.sh` includes the anchored `^agy$` process name so an agy primary or secondmate owns its home's `state/.lock`.

## Worker busy state and turn end

`../../../../../bin/fm-spawn.sh` arms no busy generation for agy and writes no sidecar, because no per-task worker writer clears a seeded record.
`fm_busy_agy_tail_busy` matches the pinned `esc to cancel` status row alone, hardcoded with no environment override, and `fm_busy_classify` reports `unknown agy-regex` rather than idle when it is absent, because a long turn can scroll the marker out of the captured tail.
Teardown removes nothing agy-specific because the spawn leaves nothing behind.

## Primary integration

Supported and verified for primary and secondmate sessions (`agy 1.5.28` Linux and `agy 1.6.3` macOS darwin).
Tracked `.agents/hooks.json` registers the primary lifecycle hooks, all relative to `.agents/` and inert in unmarked crewmate/scout worktrees:

- `SessionStart`: `../bin/fm-sessionstart-agy.sh` (Run tier; injects `bin/fm-sessionstart-run.sh` digest through `injectSteps[].systemMessage.systemMessage` and acquires `state/.lock` under the live `agy` PID).
- `PreToolUse` (`matcher: "run_command"`): `../bin/fm-arm-pretool-check.sh --agy` and `../bin/fm-cd-pretool-check.sh --agy` (reads `.toolCall.args.CommandLine`; allows with empty stdout and exit 0, denies with `{"decision":"deny","reason":"..."}` and exit 0).
- `Stop`: `../bin/fm-turnend-guard-agy.sh` (delegates to `bin/fm-turnend-guard.sh`, returns `{"decision":"continue","reason":"..."}` once per turn on `NO_TOOL_CALL` when `continuationActive` is false, and allows `USER_CANCELED`, `ERROR`, and `continuationActive: true`).

`../../../../../docs/supervision-protocols/agy.md` owns the background-notify wake protocol (`run_command` with `WaitMsBeforeAsync: 500`, `IsDaemon` omitted/false, reactive `<SYSTEM_MESSAGE>` completion wake).
`agy` does not load `.claude/settings.json`, so tracked Claude hooks do not double-fire.

The away-mode injection daemon cannot deliver to an agy primary, because its composer never reads `empty`.
`../../../../../bin/fm-afk-launch.sh` therefore refuses wherever `/afk` or `/quiet` would need it: away mode works only on a home that runs the supervision host (`../../../../../docs/supervision-host.md`), and quiet mode is unavailable.
Secondmate sessions are unaffected.
