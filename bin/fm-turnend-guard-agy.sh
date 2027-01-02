#!/usr/bin/env bash
# Antigravity CLI (agy) Stop-hook adapter for the firstmate PRIMARY turn-end guard.
#
# Registered in tracked .agents/hooks.json for agy's `Stop` event.
# Delegates primary/secondmate scoping, supervision need, and watcher health
# strictly to bin/fm-turnend-guard.sh, translating exit status 2 into agy's
# protojson continuation response (`{"decision":"continue","reason":...}`) and
# every allow/fail-open path into `{}` with exit 0.
#
# Loop and termination safety:
#   - `continuationActive: true` allows the stop so at most one forced
#     continuation runs per turn (never loops against MAX_FORCED_INVOCATIONS).
#   - Any non-empty `terminationReason` other than `NO_TOOL_CALL` (such as
#     `USER_CANCELED`, `ERROR`, `MAX_INVOCATIONS`, `MAX_FORCED_INVOCATIONS`,
#     or `MAX_TOKEN_BUDGET_EXCEEDED`) allows the stop so the guard never fights
#     user Escape or loops on an error boundary.
#   - Empty stdin, malformed JSON, or missing jq fail open with `{}` and exit 0.
#
# Usage: <Stop JSON on stdin> | bin/fm-turnend-guard-agy.sh
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

allow() {
  printf '{}\n'
  exit 0
}

PAYLOAD=$(cat 2>/dev/null || true)
[ -n "$PAYLOAD" ] || allow
command -v jq >/dev/null 2>&1 || allow

META=$(printf '%s' "$PAYLOAD" | jq -er '
  if type != "object" then error("payload")
  else
    [
      (if has("continuationActive") then
        if (.continuationActive | type) == "boolean" then (.continuationActive | tostring)
        else error("continuationActive") end
       else "false" end),
      (if has("terminationReason") then
        if (.terminationReason | type) == "string" then .terminationReason
        else error("terminationReason") end
       else "" end)
    ] | @tsv
  end
' 2>/dev/null) || allow

TAB=$(printf '\t')
CONTINUATION_ACTIVE=${META%%"$TAB"*}
TERMINATION_REASON=${META#*"$TAB"}

[ "$CONTINUATION_ACTIVE" = "true" ] && allow
if [ -n "$TERMINATION_REASON" ] && [ "$TERMINATION_REASON" != "NO_TOOL_CALL" ]; then
  allow
fi

[ -x "$SCRIPT_DIR/fm-turnend-guard.sh" ] || allow

ERR=$(mktemp "${TMPDIR:-/tmp}/fm-turnend-agy.XXXXXX") || allow
trap 'rm -f "$ERR"' EXIT

RC=0
printf '{"stop_hook_active":false}\n' | "$SCRIPT_DIR/fm-turnend-guard.sh" >/dev/null 2>"$ERR" || RC=$?
[ "$RC" -eq 2 ] || allow

REASON=$(cat "$ERR" 2>/dev/null || true)
[ -n "$REASON" ] || REASON='tasks in flight, no live watcher - repair missing watcher supervision according to the session-start operating block before ending the turn'

jq -n --arg r "$REASON" '{decision:"continue",reason:$r}' 2>/dev/null || printf '{}\n'
exit 0
