#!/usr/bin/env bash
# fm-lavish-note.sh - the Lavish board Send-hook receiver and backstop.
#
# The inbound half of the Lavish connection: a board Send reaches firstmate as
# a durable inbox note instead of depending on a live long-poll listener.
#
# Usage:
#   fm-lavish-note.sh              (read one hook payload JSON from stdin)
#   fm-lavish-note.sh --go-live    (record the connection's go-live cutoff)
#   fm-lavish-note.sh --sweep      (backstop: re-file stranded pending prompts)
#   fm-lavish-note.sh help
#
# receiver  The Lavish server (fork 0.1.97+, `--feedback-cmd` / `LAVISH_AXI_FEEDBACK_CMD`)
#           pushes one JSON payload per accepted Send: `session` (file, key,
#           status, session_ended/ended_by when the send ended the session),
#           `prompts` (the exact batch a poll would hand the agent), and `at`
#           (the server's accept time). The receiver files ONE note through
#           bin/fm-inbox.sh with `--request-id lavish:<key>:<at>` and
#           `--source lavish`; the id is stable per accepted batch, so the
#           server's one hook retry and any later re-file replay the original
#           note instead of duplicating it, and a reservation orphaned by a
#           crash is recovered by the same replay. Captain text is
#           `> `-prefixed in the body and structural lines (board, source id,
#           session, accept-at) are unprefixed trailers, so board text cannot
#           forge them. FM_HOME must be set (the server passes it with
#           `--feedback-hook-env`). Board coverage decides which home files:
#           this home claims boards under its own tree, its project clones,
#           and worker copies it recorded (state/*.meta `worktree=` lines);
#           secondmate home roots are left to those homes; a board no home
#           claims is filed by the primary home only, so a home carrying the
#           `.fm-secondmate-home` marker stands down for it. Exit 0 when the
#           note is filed or replayed, and also when the board belongs to
#           another home; nonzero otherwise so the server logs the failed hook.
#
# go-live   Writes state/lavish-note-live once with the current UTC time and
#           never moves it. The cutoff bounds the backstop: prompts accepted
#           before this moment are the stored pre-connection backlog, which
#           the captain ruled must not be checked, surfaced, or acted on, so
#           the sweep never re-files them.
#
# sweep     The backstop for a failed hook: prompts accepted by the server
#           stay queued in its session store, so the sweep re-reads that store
#           read-only and files a note for any batch no lane ever delivered,
#           on boards this home claims (see `receiver` for the coverage rule:
#           own tree, project clones, recorded worker copies, and - for the
#           primary home only - boards no home claims). Guards, in order: the
#           go-live marker must exist; each session's board must be claimed by
#           this home; the
#           batch's accept time (the newest user chat entry, updated_at as the
#           fallback) must be at or after go-live (the backlog cutoff), older
#           than the fresh-send age bound (FM_LAVISH_SWEEP_AGE seconds,
#           default 600, so the hook and the poll lanes own fresh sends), and
#           not owned by a live poll runner (state/procevent/<id>.runner with
#           a live pid). The sweep files with the SAME request id the hook
#           used, so whichever lane files first wins, the other replays, and
#           nothing is duplicated. It never polls a session and never writes
#           the Lavish state. Rate-limited by state/.lavish-note-sweep
#           (FM_LAVISH_SWEEP_INTERVAL seconds, default 60; 0 disables the
#           limit) so the watcher cycle can call it cheaply. Exit 0 always; a
#           filing failure is logged to stderr and retried next sweep.
#
# The poll lane is untouched: the batch stays queued for `lavish-axi poll`
# exactly as before, the runner's high-fidelity delivery and agent replies
# continue, and the note is firstmate's durable copy.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FM_ROOT="${FM_ROOT_OVERRIDE:-$(cd "$SCRIPT_DIR/.." && pwd)}"
STATE="${FM_STATE_OVERRIDE:-${FM_HOME:-$FM_ROOT}/state}"

die() { printf 'error: %s\n' "$1" >&2; exit 1; }
usage() { sed -n '2,/^set -u$/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'; exit 2; }

need_python() {
  command -v python3 >/dev/null 2>&1 || die "python3 is required"
}

positive_int_env() {  # <name> <default>
  local value=${!1:-}
  if [ -z "$value" ]; then
    printf '%s\n' "$2"
    return 0
  fi
  case "$value" in
    *[!0-9]*) die "$1 must be whole seconds: $value" ;;
  esac
  printf '%s\n' "$value"
}

realpath_of() {
  perl -MCwd=realpath -e '$p = realpath($ARGV[0]); defined($p) or exit 1; print "$p\n"' "$1" 2>/dev/null
}

# --- board coverage -----------------------------------------------------------
#
# Which home files a board note. This home claims a board whose real path is
# under this home's own tree, under one of its project clones, or under a
# worker copy this home recorded (state/*.meta `worktree=` lines, secondmate
# home roots excepted: those homes cover their own tree, and the secondmate
# registry's `home:` roots are honored the same way). A board no home claims
# is filed by the primary home only, so a home carrying the
# `.fm-secondmate-home` marker stands down for it. Prints `claim` or
# `skip: <reason>`; never fails, so a coverage surprise never drops a send
# silently - an unresolvable check skips rather than files, and the other
# home's sweep is the backstop.
board_coverage() {  # <board-realpath>
  local real=$1
  if [ -z "${FM_HOME:-}" ] || [ -z "$real" ]; then
    printf 'skip: no home to claim the board\n'
    return 0
  fi
  FM_LAVISH_BOARD=$real FM_LAVISH_HOME=$FM_HOME FM_LAVISH_STATE=$STATE \
    python3 <<'PY' 2>/dev/null || printf 'skip: the coverage check failed\n'
import glob, os, sys

real = os.environ["FM_LAVISH_BOARD"]
fm_home = os.environ["FM_LAVISH_HOME"]
state_dir = os.environ["FM_LAVISH_STATE"]


def meta_roots():
    claims, secondmates = [], []
    for meta in glob.glob(os.path.join(state_dir, "*.meta")):
        wt = kind = None
        try:
            for line in open(meta):
                if line.startswith("worktree=") and wt is None:
                    wt = line.split("=", 1)[1].strip()
                elif line.startswith("kind=") and kind is None:
                    kind = line.split("=", 1)[1].strip()
        except OSError:
            continue
        if not wt:
            continue
        try:
            wt = os.path.realpath(wt)
        except OSError:
            continue
        (secondmates if kind == "secondmate" else claims).append(wt)
    try:
        for line in open(os.path.join(fm_home, "data", "secondmates.md")):
            i = line.rfind(" (")
            if i == -1:
                continue
            for field in line[i + 2:].rstrip(")\n").split("; "):
                if field.startswith("home: ") and len(field) > 6:
                    secondmates.append(os.path.realpath(field[6:].strip()))
    except OSError:
        pass
    return claims, secondmates


def under(path, root):
    return bool(root) and (path == root or path.startswith(root + "/"))


claims, secondmates = meta_roots()
real = os.path.realpath(real)
fm_home = os.path.realpath(fm_home)
if any(under(real, r) for r in secondmates):
    print("skip: a secondmate home owns this board")
    sys.exit(0)
roots = [fm_home]
projects = os.path.join(fm_home, "projects")
if os.path.isdir(projects):
    roots.append(projects)
if any(under(real, r) for r in roots + claims):
    print("claim")
    sys.exit(0)
if os.path.exists(os.path.join(fm_home, ".fm-secondmate-home")):
    print("skip: an unclaimed board goes to the primary home")
else:
    print("claim")
PY
}

# --- shared note-body builder -----------------------------------------------
#
# Both lanes build the same body so a hook note and a sweep note have the same
# shape. <prompts-json> is the batch exactly as the agent-facing queue carries
# it. Every captain line is `> `-prefixed; the structural trailer is unprefixed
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
                where += ' "%s"' % (str(text)[:80])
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

# --- receiver ----------------------------------------------------------------

cmd_receive() {
  local payload tmp parsed board key status ended_by at prompts source_id request_id body
  [ -n "${FM_HOME:-}" ] || die "FM_HOME must be set for the Lavish hook receiver"
  STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
  need_python
  payload=$(cat; printf .)
  payload=${payload%.}
  [ -n "$payload" ] || die "the hook payload is empty"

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
status = session.get("status") or ""
ended_by = session.get("ended_by") if session.get("session_ended") else ""
at = data.get("at") or ""
print("\x1f".join([board, key, str(status), str(ended_by or ""), str(at)]))
PY
  ) || { rm -f -- "$tmp"; die "the hook payload is not a valid feedback object"; }
  rm -f -- "$tmp"

  IFS=$'\x1f' read -r board key status ended_by at <<<"$parsed"
  board=$(realpath_of "$board") || true
  if [ -z "$board" ]; then
    printf 'fm-lavish-note: the board path does not resolve; skipping\n' >&2
    return 0
  fi
  verdict=$(board_coverage "$board")
  case "$verdict" in
    claim) ;;
    *) printf 'fm-lavish-note: %s: %s\n' "$verdict" "$board" >&2; return 0 ;;
  esac
  [ -n "$at" ] || at=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)

  prompts=$(printf '%s\n' "$payload" | python3 -c 'import json,sys; print(json.dumps(json.load(sys.stdin).get("prompts") or []))' 2>/dev/null) \
    || prompts="[]"

  source_id=$(source_id_for "$board")
  request_id="lavish:$key:$at"
  body=$(build_note_body "$board" "$status" "${ended_by:-}" "$at" "$source_id" "$prompts")
  file_note "$request_id" "$body"
}

# --- go-live -------------------------------------------------------------------

cmd_go_live() {
  local marker staging
  [ -n "${FM_HOME:-}" ] || die "FM_HOME must be set to record go-live"
  STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
  marker="$STATE/lavish-note-live"
  mkdir -p "$STATE" || die "cannot create the state directory"
  if [ -e "$marker" ]; then
    printf 'already-live %s\n' "$(cat "$marker" 2>/dev/null)"
    return 0
  fi
  staging=$(mktemp "$STATE/.lavish-note-live.XXXXXX") || die "cannot stage the marker"
  printf '%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$staging"
  mv "$staging" "$marker"
  printf 'live %s\n' "$(cat "$marker")"
}

# --- sweep ----------------------------------------------------------------------

cmd_sweep() {
  local statedir="${LAVISH_AXI_STATE_DIR:-$HOME/.lavish-axi}"
  local marker beat interval age beat_age
  [ -n "${FM_HOME:-}" ] || die "FM_HOME must be set for the sweep"
  STATE="${FM_STATE_OVERRIDE:-$FM_HOME/state}"
  marker="$STATE/lavish-note-live"
  beat="$STATE/.lavish-note-sweep"
  [ -r "$marker" ] || return 0

  interval=$(positive_int_env FM_LAVISH_SWEEP_INTERVAL 60)
  if [ -e "$beat" ]; then
    beat_age=$(( $(date +%s) - $(stat -c %Y "$beat" 2>/dev/null || printf '0') ))
    if [ "$beat_age" -ge 0 ] && [ "$beat_age" -lt "$interval" ]; then
      return 0
    fi
  fi
  touch "$beat" 2>/dev/null || true

  [ -r "$statedir/state.json" ] || return 0
  age=$(positive_int_env FM_LAVISH_SWEEP_AGE 600)

  while IFS=$'\x1f' read -r board key status ended_by at source_id prompts; do
    verdict=$(board_coverage "$board") || verdict='skip: the coverage check failed'
    case "$verdict" in
      claim) ;;
      *) printf 'fm-lavish-note: sweep stands down, %s: %s\n' "$verdict" "$board" >&2; continue ;;
    esac
    request_id="lavish:$key:$at"
    body=$(build_note_body "$board" "$status" "$ended_by" "$at" "$source_id" "$prompts") \
      || { printf 'fm-lavish-note: cannot build the sweep body for %s\n' "$request_id" >&2; continue; }
    file_note "$request_id" "$body" || true
  done < <(
    python3 - "$statedir/state.json" "$marker" "$age" "$STATE" <<'PY'
import json, os, sys, hashlib, time, datetime

state_path, marker_path, age_s, state_dir = sys.argv[1:5]
try:
    live = open(marker_path).read().strip()
    state = json.load(open(state_path))
except Exception:
    sys.exit(0)
sessions = state.get("sessions") or {}
if not isinstance(sessions, dict):
    sys.exit(0)
now = time.time()


def iso_age(s):
    try:
        t = datetime.datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
        return now - t
    except Exception:
        return None


def runner_alive(state_dir, source_id):
    path = os.path.join(state_dir, "procevent", source_id + ".runner")
    try:
        pid = int(open(path).read().strip())
    except Exception:
        return False
    try:
        os.kill(pid, 0)
    except OSError:
        return False
    return True


for key, session in sessions.items():
    if not isinstance(session, dict):
        continue
    board = session.get("file")
    if not isinstance(board, str) or not board:
        continue
    real = os.path.realpath(board)
    prompts = session.get("prompts")
    if not isinstance(prompts, list) or not prompts:
        continue
    status = str(session.get("status") or "")
    ended_by = str(session.get("ended_by") or "")
    # The batch's accept time: the newest user chat entry, with the session's
    # updated_at as the fallback value the hook payload carried.
    at = ""
    chat = session.get("chat")
    if isinstance(chat, list):
        for entry in chat:
            if isinstance(entry, dict) and entry.get("role") == "user" \
                    and isinstance(entry.get("at"), str):
                at = entry["at"]
    if not at and isinstance(session.get("updated_at"), str):
        at = session["updated_at"]
    if not at:
        continue
    a = iso_age(at)
    if a is None:
        continue
    if at < live:
        continue  # the stored pre-go-live backlog: never re-filed
    if a < float(age_s):
        continue  # fresh: the hook and poll lanes own it
    source_id = "lavish-" + hashlib.sha256(real.encode()).hexdigest()[:16]
    if runner_alive(state_dir, source_id):
        continue  # a live poll runner owns this board
    print("\x1f".join([real, str(key), status, ended_by, at, source_id,
                       json.dumps(prompts)]))
PY
  )
  return 0
}

# --- dispatch -------------------------------------------------------------------

case "${1:-}" in
  "") cmd_receive "$@" ;;
  --go-live) shift; [ "$#" -eq 0 ] || usage; cmd_go_live ;;
  --sweep) shift; [ "$#" -eq 0 ] || usage; cmd_sweep ;;
  -h|--help|help) usage ;;
  *) usage ;;
esac
