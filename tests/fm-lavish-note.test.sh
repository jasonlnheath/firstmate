#!/usr/bin/env bash
# tests/fm-lavish-note.test.sh - the Lavish Send-hook receiver and backstop.
#
# Covers the inbound connection contract end to end at the script level:
#   - hook payload -> one inbox note (source=lavish, request-id idempotency,
#     body shape whose structural lines captain text cannot forge),
#   - the shared request-id namespace: both the receiver and the sweep key a
#     batch on the session store's transcript stamp, never on the payload's
#     updated_at, which the fork writes milliseconds after that stamp,
#   - the one configured home files every board: worker copies, boards whose
#     worker is already gone, and a stale secondmate marker never stands it
#     down,
#   - a Send & End renders the ended trailer from either lane,
#   - malformed payload refusal,
#   - the go-live cutoff: the stranded-prompt sweep never re-files the stored
#     pre-live backlog (captain's call), and only covers post-live sends,
#   - the sweep's age, live-runner, and already-covered guards (including a
#     batch main already answered while it stayed queued) plus its
#     idempotency,
#   - a poll that dies after the destructive take leaves the note's full text,
#   - the board receipt hooks: drain --ack and reply each push one line through
#     the board reply lane, and the push stands down while a live poll runner
#     owns the board.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-lavish-note)
NOTE_BIN="$ROOT/bin/fm-lavish-note.sh"
INBOX_BIN="$ROOT/bin/fm-inbox.sh"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state/procevent" "$home/state/inbox" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

run_note() {
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$NOTE_BIN" "$@"
}

run_inbox() {
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_CONFIG_OVERRIDE="$home/config" "$INBOX_BIN" "$@"
}

json_get() {
  python3 -c 'import json,sys
v=json.load(sys.stdin)
for k in sys.argv[1:]:
    if isinstance(v, list) and k.lstrip("-").isdigit():
        v=v[int(k)]
    else:
        v=v[k]
print(v)' "$@"
}

count_notes() {
  find "$1/state/inbox" -maxdepth 1 -name '*.note' 2>/dev/null | wc -l | tr -d ' '
}

count_wakes() {
  if [ -f "$1/state/.wake-queue" ]; then
    grep -c 'inbox:' "$1/state/.wake-queue" || true
  else
    printf '0\n'
  fi
}

note_body() {  # <note-file>
  awk 'found { print; next } /^--$/ { found=1 }' "$1"
}

make_board() {  # <home> <relpath>
  local board="$1/data/$2"
  mkdir -p "$(dirname "$board")"
  printf '<!doctype html><html><body><h1>board</h1></body></html>\n' >"$board"
  printf '%s\n' "$board"
}

source_id_of() {  # <board-path>
  printf 'lavish-%s\n' "$(printf '%s' "$1" | sha256sum | awk '{print substr($1,1,16)}')"
}

payload() {  # <board> <key> <at> <message> [status] [ended-by]
  python3 - "$@" <<'PY'
import json, sys
board, key, at, message = sys.argv[1:5]
status = sys.argv[5] if len(sys.argv) > 5 else "feedback"
session = {"file": board, "key": key, "status": status}
if len(sys.argv) > 6:
    session["session_ended"] = True
    session["ended_by"] = sys.argv[6]
print(json.dumps({
    "session": session,
    "prompts": [
        {"uid": "", "prompt": message, "selector": "", "tag": "message", "text": ""},
        {"uid": "2", "prompt": "make this bigger", "selector": "h1", "tag": "h1", "text": "board"},
    ],
    "dom_snapshot": "",
    "at": at,
}))
PY
}

# The Lavish session store fixture, shaped like the fork's real accept: the
# batch's user chat entries carry the transcript stamp and updated_at is a
# later, separate stamp (the fork writes them milliseconds apart). The
# receiver derives its request id from the transcript stamp, never from the
# payload's updated_at.
prime_store() {  # <statedir> <key> <chat-at> <updated-at> [agent-reply]
  mkdir -p "$1"
  python3 - "$@" <<'PY'
import json, os, sys
statedir, key, chat_at, updated_at = sys.argv[1:5]
chat = [{"role": "user", "kind": "message", "text": "accepted words",
         "at": chat_at, "receipt": "none"}]
if len(sys.argv) > 5:
    chat.append({"role": "agent", "text": sys.argv[5], "at": updated_at,
                 "receipt": "none"})
state = {"sessions": {key: {
    "file": os.path.join(statedir, "board.html"),
    "key": key,
    "status": "feedback",
    "ended_by": None,
    "updated_at": updated_at,
    "delivery_seq": 0,
    "prompts": [],
    "chat": chat,
}}}
with open(os.path.join(statedir, "state.json"), "w") as f:
    json.dump(state, f)
PY
}

# --- the receiver files one note per accepted send --------------------------

home=$(make_home recv)
board=$(make_board "$home" some-task/board.html)
statedir="$TMP_ROOT/state-recv"
prime_store "$statedir" abc123def4567890 2026-11-30T12:00:00.000Z 2026-11-30T12:00:00.481Z
export LAVISH_AXI_STATE_DIR="$statedir"

out=$(payload "$board" abc123def4567890 2026-11-30T12:00:00.481Z "please fix the header" \
  | run_note "$home") || fail "receiver should file the note"
assert_equals "1" "$(count_notes "$home")" "one hook payload files one note"
assert_equals "1" "$(count_wakes "$home")" "the filed note announces one wake"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "source=lavish" "$note" "the note records source=lavish"
assert_grep "request_id=lavish:abc123def4567890:2026-11-30T12:00:00.000Z" "$note" \
  "the request id keys on the transcript stamp, not the payload's updated_at"
body=$(note_body "$note")
assert_grep "> please fix the header" "$note" "the captain message is quoted in the body"
assert_grep "make this bigger" "$note" "each annotation prompt is kept"
assert_grep "board: $board" "$note" "the note carries the board path"
assert_grep "accept-at: 2026-11-30T12:00:00.000Z" "$note" "the note carries the accept time"
assert_grep "lavish-source: $(source_id_of "$board")" "$note" \
  "the note carries the process-event source id for the runner claim"
assert_grep "session: feedback" "$note" "the note carries the session state"
outcome=$(printf '%s' "$out" | json_get outcome)
assert_equals "created" "$outcome" "the receiver reports the created outcome"
pass "receiver files one idempotent note per accepted send"

# --- a retry of the same payload replays, never duplicates ------------------

out=$(payload "$board" abc123def4567890 2026-11-30T12:00:00.481Z "please fix the header" \
  | run_note "$home") || fail "a retry should replay"
assert_equals "1" "$(count_notes "$home")" "a retry never writes a second note"
assert_equals "1" "$(count_wakes "$home")" "a retry never appends a second wake"
assert_equals "replay" "$(printf '%s' "$out" | json_get outcome)" "the retry reports replay"
pass "hook retries are idempotent through the request id"

# --- a new accepted batch files a second note -------------------------------

prime_store "$statedir" abc123def4567890 2026-11-30T12:05:00.000Z 2026-11-30T12:05:00.512Z
out=$(payload "$board" abc123def4567890 2026-11-30T12:05:00.512Z "and the footer too" \
  | run_note "$home") || fail "a new batch should file"
assert_equals "2" "$(count_notes "$home")" "a distinct transcript stamp is a distinct note"
assert_equals "2" "$(count_wakes "$home")" "the second note announces its own wake"
pass "a distinct accepted batch files its own note"

# --- a Send & End renders the ended trailer on the hook lane ----------------

home=$(make_home recv-ended)
board=$(make_board "$home" ended/board.html)
statedir="$TMP_ROOT/state-recv-ended"
prime_store "$statedir" end1234567890abc 2026-11-30T12:00:00.000Z 2026-11-30T12:00:00.481Z
export LAVISH_AXI_STATE_DIR="$statedir"
payload "$board" end1234567890abc 2026-11-30T12:00:00.481Z "last words" feedback user \
  | run_note "$home" >/dev/null || fail "the ended fixture note should file"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "session: ended (ended by user)" "$note" \
  "a Send & End renders the same ended trailer the sweep lane renders"
pass "the receiver records a Send & End as ended"

# --- no derivable batch identity means no note ------------------------------

home=$(make_home recv-nostore)
board=$(make_board "$home" nostore/board.html)
statedir="$TMP_ROOT/state-empty"
mkdir -p "$statedir"
export LAVISH_AXI_STATE_DIR="$statedir"
payload "$board" nos1234567890abc 2026-11-30T12:00:00.481Z "words with no stamp" \
  | run_note "$home" >/dev/null 2>&1 && rc=0 || rc=$?
expect_code 1 "$rc" "a payload whose session has no transcript stamp must exit nonzero"
assert_equals "0" "$(count_notes "$home")" "no note is filed without a derivable stamp"
pass "the receiver refuses to file under a stamp the sweep could never reproduce"

# --- the one configured home files every board ------------------------------

# A board hosted in a worker copy outside the home tree is filed.
home=$(make_home worker-copy)
worker="$TMP_ROOT/pool-worktree/proj"
mkdir -p "$worker/.lavish"
printf '<html></html>\n' >"$worker/.lavish/board.html"
statedir="$TMP_ROOT/state-worker-copy"
prime_store "$statedir" wor1234567890abc 2026-11-30T12:00:00.000Z 2026-11-30T12:00:00.406Z
export LAVISH_AXI_STATE_DIR="$statedir"
payload "$worker/.lavish/board.html" wor1234567890abc 2026-11-30T12:00:00.406Z \
  "from a worker copy" | run_note "$home" >/dev/null \
  || fail "a worker-copy board should file"
assert_equals "1" "$(count_notes "$home")" "a board in a worker copy is filed"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "board: $worker/.lavish/board.html" "$note" \
  "the worker-copy board path is recorded"
pass "the receiver files boards hosted in worker copies"

# A board whose worker is already gone (no record anywhere) is still filed.
home=$(make_home unclaimed)
stranded="$TMP_ROOT/returned-slot/proj/.lavish/board.html"
mkdir -p "$(dirname "$stranded")"
printf '<html></html>\n' >"$stranded"
statedir="$TMP_ROOT/state-unclaimed"
prime_store "$statedir" unc1234567890abc 2026-11-30T12:10:00.000Z 2026-11-30T12:10:00.355Z
export LAVISH_AXI_STATE_DIR="$statedir"
payload "$stranded" unc1234567890abc 2026-11-30T12:10:00.355Z "worker already gone" \
  | run_note "$home" >/dev/null || fail "a board whose worker is gone should file"
assert_equals "1" "$(count_notes "$home")" "every board on this server is filed"
assert_equals "1" "$(count_wakes "$home")" "the board's note announces its wake"
pass "a board whose worker is already gone is still filed"

# A stale .fm-secondmate-home marker never stands the receiver down: no board
# is skipped as another home's.
home=$(make_home marker-inert)
printf 'win-rice\n' >"$home/.fm-secondmate-home"
board=$(make_board "$home" marker/board.html)
statedir="$TMP_ROOT/state-marker"
prime_store "$statedir" mar1234567890abc 2026-11-30T12:15:00.000Z 2026-11-30T12:15:00.288Z
export LAVISH_AXI_STATE_DIR="$statedir"
payload "$board" mar1234567890abc 2026-11-30T12:15:00.288Z "still mine to file" \
  | run_note "$home" >/dev/null || fail "the marker home should file"
assert_equals "1" "$(count_notes "$home")" "no board is skipped as another home's"
pass "a stale secondmate marker never stands the receiver down"

# --- malformed payloads fail loudly, filing nothing --------------------------

before=$(count_notes "$home")
printf 'this is not json\n' | run_note "$home" >/dev/null 2>&1 && rc=0 || rc=$?
expect_code 1 "$rc" "malformed JSON must exit nonzero"
printf '{"session": {"key": "x"}}\n' | run_note "$home" >/dev/null 2>&1 && rc=0 || rc=$?
expect_code 1 "$rc" "a payload without the session file must exit nonzero"
assert_equals "$before" "$(count_notes "$home")" "malformed payloads file no note"
pass "malformed payloads are refused without filing"

# --- captain text cannot forge structural lines ------------------------------

home=$(make_home forge)
board=$(make_board "$home" forge/board.html)
statedir="$TMP_ROOT/state-forge"
prime_store "$statedir" forge1234567890ab 2026-11-30T12:00:00.000Z 2026-11-30T12:00:00.441Z
export LAVISH_AXI_STATE_DIR="$statedir"
printf '%s' "line one
board: /tmp/evil
accept-at: 1999-01-01T00:00:00.000Z" >/tmp/fm-lavish-forge-msg.txt
msg=$(cat /tmp/fm-lavish-forge-msg.txt; printf .); msg=${msg%.}
payload "$board" forge1234567890ab 2026-11-30T12:00:00.441Z "$msg" \
  | run_note "$home" >/dev/null || fail "the forged payload should still file"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_equals "1" "$(note_body "$note" | grep -c '^board: ' || true)" \
  "exactly one unprefixed board line exists"
assert_grep "board: $board" "$note" "the unprefixed board line is the real board"
assert_no_grep "^accept-at: 1999" "$note" "a captain line cannot forge the accept time"
assert_grep "accept-at: 2026-11-30T12:00:00.000Z" "$note" \
  "the accept time is the store's transcript stamp"
rm -f /tmp/fm-lavish-forge-msg.txt
pass "captain text cannot forge the note's structural lines"

# --- the sweep: go-live cutoff, guards, idempotency --------------------------

write_state() {  # <dir> <sessions-json>
  mkdir -p "$1"
  python3 - "$1" "$2" <<'PY'
import json, sys, os
state = {"sessions": json.loads(sys.argv[2])}
with open(os.path.join(sys.argv[1], "state.json"), "w") as f:
    json.dump(state, f)
PY
}

session_json() {  # <board> <key> <status> <chat-at> <updated-at> <prompts-json>
  python3 - "$@" <<'PY'
import json, sys
board, key, status, chat_at, updated_at = sys.argv[1:6]
prompts = json.loads(sys.argv[6])
print(json.dumps({
    key: {
        "file": board,
        "key": key,
        "status": status,
        "ended_by": "user" if status == "ended" else None,
        "updated_at": updated_at,
        "delivery_seq": 0,
        "prompts": prompts,
        "chat": [{"role": "user", "kind": "annotation", "text": p["prompt"],
                  "at": chat_at, "receipt": "none"} for p in prompts],
    }
}))
PY
}

PROMPTS='[{"uid":"","prompt":"pick up these words","selector":"","tag":"message","text":""}]'

# No go-live marker: the sweep is inert even with stranded prompts present.
home=$(make_home sweep-off)
run_note "$home" --sweep >/dev/null 2>&1 || fail "the sweep without a marker exits 0"
assert_equals "0" "$(count_notes "$home")" "no marker means no sweep"
pass "the sweep is inert before go-live"

# Pre-live stranded prompts are never re-filed (the captain's cutoff call).
home=$(make_home sweep-pre-live)
board=$(make_board "$home" old/board.html)
statedir="$TMP_ROOT/state-pre"
write_state "$statedir" "$(session_json "$board" old1234567890abcd ended \
  2026-10-04T23:05:33.406Z 2026-10-04T23:05:33.512Z "$PROMPTS")"
printf '2026-11-30T00:00:00Z\n' >"$home/state/lavish-note-live"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the sweep should exit 0"
assert_equals "0" "$(count_notes "$home")" "pre-live stranded prompts are never re-filed"
pass "the go-live cutoff never re-files the stored backlog"

# Post-live stranded prompts are filed, with the same request-id namespace.
home=$(make_home sweep-on)
board=$(make_board "$home" live/board.html)
statedir="$TMP_ROOT/state-on"
write_state "$statedir" "$(session_json "$board" live1234567890ab ended \
  2026-11-30T09:00:00.000Z 2026-11-30T09:00:00.481Z "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the sweep should exit 0"
assert_equals "1" "$(count_notes "$home")" "post-live stranded prompts are re-filed"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "request_id=lavish:live1234567890ab:2026-11-30T09:00:00.000Z" "$note" \
  "the sweep reuses the hook's request-id namespace"
assert_grep "> pick up these words" "$note" "the stranded words reach the note body"
assert_grep "board: $board" "$note" "the sweep note carries the board path"
assert_grep "session: ended (ended by user)" "$note" \
  "the sweep renders the ended trailer the receiver renders"
# Idempotent: a second sweep files nothing new.
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the second sweep should exit 0"
assert_equals "1" "$(count_notes "$home")" "the sweep is idempotent"
pass "the sweep re-files post-live stranded prompts exactly once"

# A live poll runner owns the board: the sweep stands down.
home=$(make_home sweep-runner)
board=$(make_board "$home" runner/board.html)
statedir="$TMP_ROOT/state-runner"
write_state "$statedir" "$(session_json "$board" run1234567890abc feedback \
  2026-11-30T09:00:00.000Z 2026-11-30T09:00:00.393Z "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
printf '%s\n' "$$" >"$home/state/procevent/$(source_id_of "$board").runner"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the sweep should exit 0"
assert_equals "0" "$(count_notes "$home")" "a live runner's board is not swept"
pass "the sweep stands down while a poll runner owns the board"

# The hook already covered the batch: with the fork's real differing stamps
# (payload at = updated_at, transcript entry ms earlier) both lanes still
# derive ONE id, so the sweep replays, never a second note.
home=$(make_home sweep-covered)
board=$(make_board "$home" covered/board.html)
statedir="$TMP_ROOT/state-covered"
write_state "$statedir" "$(session_json "$board" cov1234567890abc feedback \
  2026-11-30T09:00:00.000Z 2026-11-30T09:00:00.317Z "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
export LAVISH_AXI_STATE_DIR="$statedir"
payload "$board" cov1234567890abc 2026-11-30T09:00:00.317Z "pick up these words" \
  | run_note "$home" >/dev/null || fail "the hook-side fixture note should file"
assert_equals "1" "$(count_notes "$home")" "the hook files its note first"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the sweep should exit 0"
assert_equals "1" "$(count_notes "$home")" "a batch the hook already filed is never duplicated"
assert_equals "1" "$(count_wakes "$home")" "the replay appends no second wake"
pass "the sweep skips batches the hook already filed"

# A reply answers the note but does not clear the queued prompts (only a
# poll's take does) and does not move the batch's transcript stamp: the sweep
# still replays the one note, never a second.
python3 - "$statedir/state.json" <<'PY'
import json, sys
path = sys.argv[1]
state = json.load(open(path))
for session in state["sessions"].values():
    session["chat"].append({"role": "agent", "text": "fm: on it",
                            "at": "2026-11-30T09:02:11.914Z", "receipt": "none"})
    session["updated_at"] = "2026-11-30T09:02:11.914Z"
json.dump(state, open(path, "w"))
PY
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the post-reply sweep should exit 0"
assert_equals "1" "$(count_notes "$home")" "an answered-but-queued batch is never re-filed"
assert_equals "1" "$(count_wakes "$home")" "the post-reply replay appends no second wake"
pass "the sweep replays a batch main already answered while it stayed queued"

# Fresh sends are left to the hook and poll lanes.
home=$(make_home sweep-fresh)
board=$(make_board "$home" fresh/board.html)
statedir="$TMP_ROOT/state-fresh"
fresh_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
write_state "$statedir" "$(session_json "$board" fre1234567890abc feedback \
  "$fresh_at" "$fresh_at" "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the sweep should exit 0"
assert_equals "0" "$(count_notes "$home")" "fresh pending prompts wait for the faster lanes"
pass "fresh sends are not swept while the fast lanes own them"

# The sweep covers a stranded board in a worker copy the worker abandoned.
home=$(make_home sweep-worker)
worker2="$TMP_ROOT/pool-worktree-2/proj"
mkdir -p "$worker2/.lavish"
printf '<html></html>\n' >"$worker2/.lavish/board.html"
statedir="$TMP_ROOT/state-worker"
write_state "$statedir" "$(session_json "$worker2/.lavish/board.html" \
  swk1234567890abc feedback 2026-11-30T09:00:00.000Z 2026-11-30T09:00:00.221Z "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the sweep should exit 0"
assert_equals "1" "$(count_notes "$home")" "a stranded worker-copy board is swept"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "> pick up these words" "$note" "the abandoned worker's words reach the note"
pass "the sweep files stranded worker-copy boards"

# A poll that dies after the destructive take (takeFeedback consumes the
# queued batch) still leaves the hook's note holding the full text.
home=$(make_home poll-take)
board=$(make_board "$home" poll-take/board.html)
statedir="$TMP_ROOT/state-poll-take"
write_state "$statedir" "$(session_json "$board" \
  pol1234567890abc feedback 2026-11-30T09:00:00.000Z 2026-11-30T09:00:00.298Z "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
export LAVISH_AXI_STATE_DIR="$statedir"
payload "$board" pol1234567890abc 2026-11-30T09:00:00.298Z "the whole batch text" \
  | run_note "$home" >/dev/null || fail "the hook-side note should file"
python3 - "$statedir/state.json" <<'PY'
import json, sys
path = sys.argv[1]
state = json.load(open(path))
for session in state["sessions"].values():
    session["prompts"] = []      # the poll's takeFeedback consumed the batch
    session["delivery_seq"] = 1
json.dump(state, open(path, "w"))
PY
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "> the whole batch text" "$note" "the note holds the message after the take"
assert_grep "make this bigger" "$note" "every annotation of the taken batch survives"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the post-take sweep should exit 0"
assert_equals "1" "$(count_notes "$home")" "the taken batch is not re-filed"
pass "a poll dying after the take leaves the note holding the full text"

# --- go-live is recorded once and never moved --------------------------------

home=$(make_home golive)
run_note "$home" --go-live >/dev/null || fail "go-live should record the marker"
[ -r "$home/state/lavish-note-live" ] || fail "go-live writes the marker"
marker=$(cat "$home/state/lavish-note-live")
sleep 1
run_note "$home" --go-live >/dev/null 2>&1 || fail "a second go-live exits 0"
assert_equals "$marker" "$(cat "$home/state/lavish-note-live")" "go-live never moves"
pass "the go-live marker is written once and stays fixed"

# --- the board receipt hooks --------------------------------------------------
#
# The push reaches the board through the shared reply adapter. A stubbed
# lavish-axi on PATH records the reply; a fake session store gives the adapter
# its host; the journal records every push, skip, and failure.

make_stub() {  # <stubdir> <log>
  mkdir -p "$1"
  cat >"$1/lavish-axi" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$2"
[ "\$1" = "--version" ] && printf 'lavish-axi 0.1.97\n' && exit 0
prev=""
for a in "\$@"; do
  if [ "\$prev" = "--agent-reply-file" ]; then
    { printf 'reply-line: '; cat "\$a"; } >>"$2"
  fi
  prev="\$a"
done
printf 'sent\n'
exit 0
EOF
  chmod +x "$1/lavish-axi"
}

fake_session_store() {  # <statedir> <board> <key> <chat-at> <updated-at>
  mkdir -p "$1"
  python3 - "$@" <<'PY'
import json, os, sys
statedir, board, key, chat_at, updated_at = sys.argv[1:6]
state = {"sessions": {key: {
    "file": os.path.realpath(board),
    "url": "http://127.0.0.1:4387/session/%s" % ("0" * 16),
    "status": "feedback",
    "updated_at": updated_at,
    "chat": [{"role": "user", "kind": "message", "text": "a board message",
              "at": chat_at, "receipt": "none"}],
}}}
with open(os.path.join(statedir, "state.json"), "w") as f:
    json.dump(state, f)
PY
}

journal_lines() {
  [ -f "$1/state/lavish/receipt-journal.jsonl" ] \
    && wc -l <"$1/state/lavish/receipt-journal.jsonl" | tr -d ' ' \
    || printf '0\n'
}

home=$(make_home receipt)
board=$(make_board "$home" receipt/board.html)
stublog="$TMP_ROOT/stub-reply.log"
make_stub "$TMP_ROOT/stubbin" "$stublog"
fake_session_store "$TMP_ROOT/state-receipt" "$board" rec1234567890abc \
  2026-11-30T12:00:00.000Z 2026-11-30T12:00:00.481Z
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/state-receipt"
out=$(payload "$board" rec1234567890abc 2026-11-30T12:00:00.481Z "a board message" \
  | run_note "$home") || fail "the receipt fixture note should file"
id=$(printf '%s' "$out" | json_get id)

PATH="$TMP_ROOT/stubbin:$PATH" LAVISH_AXI_STATE_DIR="$TMP_ROOT/state-receipt" \
  run_inbox "$home" drain --ack "$id" >/dev/null 2>&1 || fail "drain --ack should succeed"
assert_equals "1" "$(journal_lines "$home")" "the ack pushes one board receipt"
assert_grep "reply $board" "$stublog" "the receipt posts through lavish-axi reply"
assert_grep "fm: picked up - note $id" "$stublog" "the picked-up line names the note"

PATH="$TMP_ROOT/stubbin:$PATH" LAVISH_AXI_STATE_DIR="$TMP_ROOT/state-receipt" \
  run_inbox "$home" reply "$id" "the fix is in" >/dev/null 2>&1 || fail "reply should succeed"
assert_equals "2" "$(journal_lines "$home")" "the reply pushes a second board receipt"
assert_grep "fm: the fix is in" "$stublog" "the answer is the pushed reply"
pass "drain --ack and reply each push one receipt to the board"

# A live runner stands the receipt push down.
home=$(make_home receipt-runner)
board=$(make_board "$home" rr/board.html)
prime_store "$TMP_ROOT/state-receipt-rr" rr1234567890abcde \
  2026-11-30T12:00:00.000Z 2026-11-30T12:00:00.481Z
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/state-receipt-rr"
out=$(payload "$board" rr1234567890abcde 2026-11-30T12:00:00.481Z "worker is on it" \
  | run_note "$home") || fail "the runner fixture note should file"
id=$(printf '%s' "$out" | json_get id)
printf '%s\n' "$$" >"$home/state/procevent/$(source_id_of "$board").runner"
stublog2="$TMP_ROOT/stub-reply2.log"
make_stub "$TMP_ROOT/stubbin2" "$stublog2"
PATH="$TMP_ROOT/stubbin2:$PATH" LAVISH_AXI_STATE_DIR="$TMP_ROOT/state-receipt" \
  run_inbox "$home" drain --ack "$id" >/dev/null 2>&1 || fail "drain --ack should succeed"
assert_equals "1" "$(journal_lines "$home")" "the skip is journaled"
assert_absent "$stublog2" "no reply is posted while the runner is live"
pass "a live runner owns the board conversation and the push stands down"

# Non-lavish notes never touch the board lane.
home=$(make_home receipt-plain)
plain_out=$(run_inbox "$home" note "plain words") || fail "plain note should file"
pid=${plain_out#queued }
pid=${pid%%$'\n'*}
stublog3="$TMP_ROOT/stub-reply3.log"
make_stub "$TMP_ROOT/stubbin3" "$stublog3"
PATH="$TMP_ROOT/stubbin3:$PATH" LAVISH_AXI_STATE_DIR="$TMP_ROOT/state-receipt" \
  run_inbox "$home" drain --ack "$pid" >/dev/null 2>&1 || fail "drain --ack should succeed"
PATH="$TMP_ROOT/stubbin3:$PATH" LAVISH_AXI_STATE_DIR="$TMP_ROOT/state-receipt" \
  run_inbox "$home" reply "$pid" "an answer" >/dev/null 2>&1 || fail "reply should succeed"
assert_equals "0" "$(journal_lines "$home")" "plain notes never journal a board receipt"
assert_absent "$stublog3" "plain notes never reach the board"
pass "receipt hooks fire only for source=lavish notes"

