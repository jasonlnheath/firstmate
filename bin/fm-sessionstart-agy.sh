#!/usr/bin/env bash
# Antigravity CLI (agy) session-open adapter: the RUN tier transport for agy.
#
# Registered in tracked .agents/hooks.json for agy's `SessionStart` event.
# It is a thin transport around bin/fm-sessionstart-run.sh, which remains the
# single owner of source routing, primary/secondmate scope eligibility, and the
# digest itself.
#
# agy injects a SessionStart hook's `injectSteps[].systemMessage.systemMessage`
# straight into model context before the first turn, so the session lock is
# acquired and the digest lands without model discretion (verified live on
# agy 1.5.28 Linux and agy 1.6.3 macOS).
#
# Usage: fm-sessionstart-agy.sh [--source <source>]
# Defaults to --source startup because agy's SessionStart payload carries no
# Claude-style `source` field.
#
# Every path exits 0 and prints a valid protojson object (`{}` on no-op/fail-open
# or `{"injectSteps":[...]}` when a digest is produced), so a failed or
# out-of-scope hook never blocks session initialization or logs a parse error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SOURCE=startup
while [ $# -gt 0 ]; do
  case "$1" in
    --source)
      SOURCE=${2:-startup}
      if [ $# -ge 2 ]; then shift 2; else shift; fi
      ;;
    --source=*) SOURCE=${1#--source=}; shift ;;
    *) shift ;;
  esac
done

# Drain piped hook payload so the caller never sees EPIPE; skip terminal stdin.
if [ ! -t 0 ]; then
  cat >/dev/null 2>&1 || true
fi

# Capture through a temp file rather than a $(...) subshell so the process
# tree stays one hop shallower and bin/fm-harness.sh's 8-hop ancestry walk
# always reaches the launching `agy` process through fm_run_timed.
OUT=$(mktemp "${TMPDIR:-/tmp}/fm-sessionstart-agy.XXXXXX" 2>/dev/null) || {
  printf '{}\n'
  exit 0
}
trap 'rm -f "$OUT"' EXIT

"$SCRIPT_DIR/fm-sessionstart-run.sh" --source "$SOURCE" </dev/null >"$OUT" 2>/dev/null || true
if [ -s "$OUT" ] && command -v jq >/dev/null 2>&1; then
  jq -Rs '{injectSteps:[{systemMessage:{systemMessage:.}}]}' <"$OUT" 2>/dev/null || printf '{}\n'
else
  printf '{}\n'
fi
exit 0
