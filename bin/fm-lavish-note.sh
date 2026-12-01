#!/usr/bin/env bash
# fm-lavish-note.sh - the Lavish board Send-hook receiver.
#
# The inbound half of the Lavish connection: a board Send reaches firstmate as
# a durable inbox note instead of depending on a live long-poll listener.
#
# Usage:
#   fm-lavish-note.sh              (read one hook payload JSON from stdin)
#   fm-lavish-note.sh help
#
# receiver  The Lavish server (fork with durable feedback delivery,
#           `--feedback-cmd` / `LAVISH_AXI_FEEDBACK_CMD`) records every
#           accepted Send in its on-disk feedback outbox under a stable
#           `batch_id` before it answers the send, then hands this receiver
#           one JSON payload per batch - `batch_id`, `session` (file, key,
#           status, session_ended/ended_by when the send ended the session),
#           `prompts` (the exact batch a poll would hand the agent), and `at`
#           (the server's accept time) - retrying until the receiver exits 0,
#           across server restarts. The receiver files ONE note through
#           bin/fm-inbox.sh with `--request-id lavish:<key>:<batch_id>` and
#           `--source lavish`: the batch id never changes for the life of a
#           batch, so every retry replays the original note instead of
#           duplicating it, and a reservation orphaned by a crash is recovered
#           by the same replay. Coverage needs the serving Lavish to be that
#           fork build: a payload with no `batch_id` (an older build) still
#           files, keyed instead on the batch's transcript stamp read from the
#           session store (the newest user chat entry for the key at or before
#           the payload's `at`, in the server's LAVISH_AXI_STATE_DIR/
#           state.json, which the hook child inherits) - never on `at` itself,
#           which the fork stamps after this batch's transcript entry and
#           after any later batch's, so an interleaved accept cannot adopt a
#           later batch's stamp as this batch's identity. A Send that ended
#           the session is recorded as `ended` whatever the payload's status
#           line says. Captain text is `> `-prefixed in the body and
#           structural lines (board, source id, session, accept-at) are
#           unprefixed trailers, so board text cannot forge them. FM_HOME must
#           be set (the server passes it with `--feedback-hook-env`). The one
#           configured home files every board whose path resolves - worker
#           copies, returned slots, anywhere on this computer's Lavish server
#           - and nothing is skipped as another home's, so a send is never
#           dropped for lack of an owner (second mates run on other computers
#           against their own Lavish stores, outside this connection). Exit 0
#           when the note is filed or replayed (an already-filed batch) and
#           when the board path does not resolve, the one deliberate
#           non-claim. A payload whose CONTENT keeps a note from being filed -
#           unparseable JSON, a missing session field, no derivable identity,
#           or a body over FM_LAVISH_NOTE_MAX_BYTES (default 65536) - is never
#           a permanent failure: the fork delivers batches oldest-first, so
#           one permanently-rejected batch would block every later Send;
#           instead the full payload is saved under state/lavish/payload-<hash>.json
#           and a short note pointing at it is filed under a retry-safe
#           fallback request id, then the receiver exits 0. Nonzero only for
#           conditions a retry can fix (the inbox being down, staging
#           failures), so the outbox keeps retrying until the captain's words
#           are durable.
#
# The poll lane is untouched: the batch stays queued for `lavish-axi poll`
# exactly as before, the runner's high-fidelity delivery and agent replies
# continue, and the note is firstmate's durable copy.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
STATE="${FM_STATE_OVERRIDE:-${FM_HOME:-$FM_ROOT}/state}"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1}//'; exit 2; }

need_python() {
  command -v python3 >/dev/null 2>&1 || die "python3 is required"
}

realpath_of() {
  perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$1" 2>/dev/null
}

# --- note-body builder ---------------------------------------------------------
#
# <prompts-json> is the batch exactly as the agent-facing queue carries it.
# Every captain line is `> `-prefixed; the structural trailer is unprefixed
# and therefore unforgeable by board text.
build_note_body() {  # <board> <status> <ended-by> <at> <source-id> <prompts-json>
  need_python
  python3 - "$@" <<'PY'
import json, sys
board, status, ended_by, at, source_id, prompts_raw = sys.argv[1:7]
try:
    prompts = json.loads(prompts_raw)
except Exception:
    prompts = []
if not isinstance(prompts, list):
    prompts = []


def quote(text):
    text = "" if text is None else str(text)
    lines = text.splitlines() or [""]
    return "\n".join("> " + line for line in lines)


parts = []
for p in prompts:
    if not isinstance(p, dict):
        continue
    prompt = p.get("prompt", "")
    uid = str(p.get("uid", "") or "")
    tag = p.get("tag", "")
    text = p.get("text", "")
    if tag == "message" and not uid:
        parts.append(quote(prompt))
    else:
        where = ""
        if tag and tag != "message":
            where = " [%s" % tag
            if text:
                where += ' "%s"' % (" ".join(str(text).split())[:80])
            where += "]"
        parts.append("> (%s)%s\n%s" % (uid or "note", where, quote(prompt)))

state = status if status != "ended" else "ended (ended by %s)" % (ended_by or "user")
out = []
if parts:
    out.append("\n".join(parts))
out.append("")
out.append("board: %s" % board)
if source_id:
    out.append("lavish-source: %s" % source_id)
out.append("session: %s" % state)
out.append("accept-at: %s" % at)
print("\n".join(out))
PY
}

file_note() {  # <request-id> <body>  ->  0 filed/replayed, nonzero failure
  local request_id=$1 body=$2 out outcome rc=0
  out=$(printf '%s' "$body" | FM_HOME="$FM_HOME" FM_STATE_OVERRIDE="$STATE" \
    "$FM_ROOT/bin/fm-inbox.sh" note --request-id "$request_id" --source lavish --json -) \
    || rc=$?
  if [ "$rc" -ne 0 ]; then
    printf 'fm-lavish-note: filing %s failed (exit %s)\n' "$request_id" "$rc" >&2
    return "$rc"
  fi
  printf '%s\n' "$out"
  outcome=$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["outcome"])' 2>/dev/null) \
    || outcome=""
  case "$outcome" in
    created|replay) return 0 ;;
    *) printf 'fm-lavish-note: unexpected filing outcome for %s: %s\n' "$request_id" "$outcome" >&2; return 1 ;;
  esac
}

source_id_for() {  # <board> -> id or empty
  local id
  id=$("$FM_ROOT/bin/fm-procevent-lavish.sh" source-id "$1" 2>/dev/null) || id=""
  case "$id" in lavish-[0-9a-f]*) printf '%s\n' "$id" ;; esac
}

# --- content-failure fallback --------------------------------------------------
#
# The fork delivers batches oldest-first, so one batch the receiver always
# rejects would block every later Send. Any failure derived from the payload's
# own content is therefore never permanent: the payload is saved under
# state/lavish/payload-<hash>.json (the hash of the payload bytes, so a retry
# of the same batch reuses the same file and the same request id) and a short
# note pointing at it is filed instead. Only conditions a retry can fix keep
# the nonzero exit.
payload_fallback() {  # <payload> <reason> [board] [key] [at]
  local payload=$1 reason=$2 board=${3:-} key=${4:-} at=${5:-}
  local hash dir path tmp body request_id source_id
  need_python
  hash=$(printf '%s' "$payload" | sha256sum | awk '{print substr($1,1,16)}')
  dir="$STATE/lavish"
  path="$dir/payload-$hash.json"
  if [ ! -e "$path" ]; then
    mkdir -p "$dir" || die "cannot create $dir for the saved payload"
    tmp=$(mktemp "$dir/.payload-$hash.XXXXXX") || die "cannot stage the saved payload"
    printf '%s\n' "$payload" >"$tmp"
    mv "$tmp" "$path"
  fi
  request_id="lavish:${key:-nosession}:fallback-$hash"
  source_id=""
  [ -z "$board" ] || source_id=$(source_id_for "$board")
  body="> the Lavish board delivered a payload that could not be turned into a note.
> reason: $reason
> the complete payload is saved at $path
"
  [ -n "$board" ] && body="$body
board: $board
"
  [ -n "$source_id" ] && body="$body
lavish-source: $source_id
"
  body="$body
session: unfileable payload
accept-at: ${at:-unknown}
"
  printf 'fm-lavish-note: filing the saved-payload note for %s (%s)\n' "$request_id" "$reason" >&2
  file_note "$request_id" "$body"
}

# The batch's accept stamp from the server's own session store, for a payload
# an older build sent without a batch_id: the newest user chat entry for the
# key at or before the bound (the payload's `at`, which the fork stamps after
# this batch's entry and before any later batch's).
store_accept_at() {  # <statedir> <key> <bound-at> -> stamp or empty
  [ -r "$1/state.json" ] || return 0
  python3 - "$1/state.json" "$2" "$3" <<'PY'
import json, sys
try:
    sessions = (json.load(open(sys.argv[1])) or {}).get("sessions") or {}
except Exception:
    sys.exit(0)
session = sessions.get(sys.argv[2])
if not isinstance(session, dict):
    sys.exit(0)
bound = sys.argv[3]
at = ""
chat = session.get("chat")
if isinstance(chat, list):
    for entry in chat:
        if isinstance(entry, dict) and entry.get("role") == "user" \
                and isinstance(entry.get("at"), str) \
                and (not bound or entry["at"] <= bound):
            at = entry["at"]
print(at)
PY
}

# --- receiver ----------------------------------------------------------------

cmd_receive() {
  local payload tmp parsed board key status ended_by batch_id at prompts source_id request_id body statedir stamp max
  [ -n "${FM_HOME:-}" ] || die "FM_HOME must be set for the Lavish hook receiver"
  STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
  need_python
  payload=$(cat; printf .)
  payload=${payload%.}
  [ -n "$payload" ] \
    || { payload_fallback "$payload" "the hook payload was empty"; return $?; }

  tmp=$(mktemp "${TMPDIR:-/tmp}/fm-lavish-payload.XXXXXX") || die "cannot stage the payload"
  printf '%s\n' "$payload" >"$tmp"

  parsed=$(python3 - "$tmp" <<'PY'
import json, sys
try:
    data = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(1)
session = data.get("session") or {}
board = session.get("file")
key = session.get("key")
if not isinstance(board, str) or not board or not isinstance(key, str) or not key:
    sys.exit(1)
ended = bool(session.get("session_ended"))
status = "ended" if ended else str(session.get("status") or "")
ended_by = str(session.get("ended_by") or "") if ended else ""
batch_id = data.get("batch_id")
batch_id = batch_id.strip() if isinstance(batch_id, str) else ""
at = data.get("at")
at = at.strip() if isinstance(at, str) else ""
prompts = data.get("prompts")
print("\x1f".join([board, key, status, ended_by, batch_id, at,
                   json.dumps(prompts if isinstance(prompts, list) else [])]))
PY
  ) || { rm -f -- "$tmp"; payload_fallback "$payload" \
        "the hook payload is not a valid feedback object"; return $?; }
  rm -f -- "$tmp"

  IFS=$'\x1f' read -r board key status ended_by batch_id at prompts <<<"$parsed"
  board=$(realpath_of "$board") || true
  if [ -z "$board" ]; then
    printf 'fm-lavish-note: the board path does not resolve; skipping\n' >&2
    return 0
  fi

  if [ -n "$batch_id" ]; then
    request_id="lavish:$key:$batch_id"
  else
    statedir="${LAVISH_AXI_STATE_DIR:-$HOME/.lavish-axi}"
    stamp=$(store_accept_at "$statedir" "$key" "$at")
    if [ -n "$stamp" ]; then
      request_id="lavish:$key:$stamp"
      at="$stamp"
    else
      payload_fallback "$payload" \
        "no transcript accept stamp for session $key in $statedir/state.json" \
        "$board" "$key" "$at"
      return $?
    fi
  fi

  source_id=$(source_id_for "$board")
  body=$(build_note_body "$board" "$status" "${ended_by:-}" "$at" "$source_id" "$prompts") \
    || { payload_fallback "$payload" "cannot build the note body" \
         "$board" "$key" "$at"; return $?; }
  max=${FM_LAVISH_NOTE_MAX_BYTES:-65536}
  case "$max" in *[!0-9]*|'') max=65536 ;; esac
  if [ "${#body}" -gt "$max" ]; then
    payload_fallback "$payload" "the note body exceeds the $max-byte bound" \
      "$board" "$key" "$at"
    return $?
  fi
  file_note "$request_id" "$body"
}

# --- dispatch -------------------------------------------------------------------

case "${1:-}" in
  "") cmd_receive "$@" ;;
  -h|--help|help) usage ;;
  *) usage ;;
esac
