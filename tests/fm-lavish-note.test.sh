#!/usr/bin/env bash
# tests/fm-lavish-note.test.sh - the Lavish Send-hook receiver and backstop.
#
# Covers the inbound connection contract end to end at the script level:
#   - hook payload -> one inbox note (source=lavish, request-id idempotency,
#     body shape whose structural lines captain text cannot forge),
#   - board coverage: recorded worker copies are filed, an unclaimed board
#     goes to the primary home, secondmate homes stand down for unclaimed
#     boards and leave each other's roots alone,
#   - malformed payload refusal,
#   - the go-live cutoff: the stranded-prompt sweep never re-files the stored
#     pre-live backlog (captain's call), and only covers post-live sends,
#   - the sweep's age, live-runner, already-covered, and coverage guards plus
#     its idempotency (the hook and the sweep share one request-id namespace),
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

payload() {  # <board> <key> <at> <message> [status]
  python3 - "$@" <<'PY'
import json, sys
board, key, at, message = sys.argv[1:5]
status = sys.argv[5] if len(sys.argv) > 5 else "feedback"
print(json.dumps({
    "session": {"file": board, "key": key, "status": status},
    "prompts": [
        {"uid": "", "prompt": message, "selector": "", "tag": "message", "text": ""},
        {"uid": "2", "prompt": "make this bigger", "selector": "h1", "tag": "h1", "text": "board"},
    ],
    "dom_snapshot": "",
    "at": at,
}))
PY
}

# --- the receiver files one note per accepted send --------------------------

home=$(make_home recv)
board=$(make_board "$home" some-task/board.html)

out=$(payload "$board" abc123def4567890 2026-11-30T12:00:00.000Z "please fix the header" \
  | run_note "$home") || fail "receiver should file the note"
assert_equals "1" "$(count_notes "$home")" "one hook payload files one note"
assert_equals "1" "$(count_wakes "$home")" "the filed note announces one wake"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "source=lavish" "$note" "the note records source=lavish"
assert_grep "request_id=lavish:abc123def4567890:2026-11-30T12:00:00.000Z" "$note" \
  "the request id is the accepted session key and accept time"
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

out=$(payload "$board" abc123def4567890 2026-11-30T12:00:00.000Z "please fix the header" \
  | run_note "$home") || fail "a retry should replay"
assert_equals "1" "$(count_notes "$home")" "a retry never writes a second note"
assert_equals "1" "$(count_wakes "$home")" "a retry never appends a second wake"
assert_equals "replay" "$(printf '%s' "$out" | json_get outcome)" "the retry reports replay"
pass "hook retries are idempotent through the request id"

# --- a new accepted batch files a second note -------------------------------

out=$(payload "$board" abc123def4567890 2026-11-30T12:05:00.000Z "and the footer too" \
  | run_note "$home") || fail "a new batch should file"
assert_equals "2" "$(count_notes "$home")" "a distinct accept time is a distinct note"
assert_equals "2" "$(count_wakes "$home")" "the second note announces its own wake"
pass "a distinct accepted batch files its own note"

# --- board coverage: who files which board ----------------------------------

# A board hosted in a recorded worker copy (state/*.meta worktree=) is filed.
home=$(make_home worker-copy)
worker="$TMP_ROOT/pool-worktree/proj"
mkdir -p "$worker/.lavish"
printf '<html></html>\n' >"$worker/.lavish/board.html"
printf 'endpoint_task_id=some-task\nworktree=%s\nkind=ship\n' "$worker" \
  >"$home/state/some-task.meta"
payload "$worker/.lavish/board.html" wor1234567890abc 2026-11-30T12:00:00.000Z \
  "from a worker copy" | run_note "$home" >/dev/null \
  || fail "a worker-copy board should file"
assert_equals "1" "$(count_notes "$home")" "a recorded worker copy's board is filed"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "board: $worker/.lavish/board.html" "$note" \
  "the worker-copy board path is recorded"
pass "the receiver files boards hosted in recorded worker copies"

# A board whose worker is already gone (no record anywhere) is unclaimed and
# goes to the primary home.
home=$(make_home unclaimed)
stranded="$TMP_ROOT/returned-slot/proj/.lavish/board.html"
mkdir -p "$(dirname "$stranded")"
printf '<html></html>\n' >"$stranded"
payload "$stranded" unc1234567890abc 2026-11-30T12:10:00.000Z "worker already gone" \
  | run_note "$home" >/dev/null || fail "an unclaimed board should file at the primary"
assert_equals "1" "$(count_notes "$home")" "the primary home files the unclaimed board"
assert_equals "1" "$(count_wakes "$home")" "the unclaimed board's note announces its wake"
pass "a board whose worker is already gone goes to the primary home"

# A secondmate home (the .fm-secondmate-home marker) never files an
# unclaimed board: the primary owns it.
matehome=$(make_home mate)
printf 'win-rice\n' >"$matehome/.fm-secondmate-home"
payload "$stranded" mat1234567890abc 2026-11-30T12:15:00.000Z "not mine" \
  | run_note "$matehome" >/dev/null 2>&1 || fail "the secondmate receiver exits 0"
assert_equals "0" "$(count_notes "$matehome")" "a secondmate files no unclaimed board"
pass "a secondmate home stands down for unclaimed boards"

# Boards under a secondmate home root belong to that secondmate, never to the
# primary that recorded the secondmate's spawn.
home=$(make_home with-mate)
mate_root="$TMP_ROOT/mate-home"
mkdir -p "$mate_root/.lavish"
printf '<html></html>\n' >"$mate_root/.lavish/board.html"
printf 'endpoint_task_id=win-rice\nworktree=%s\nkind=secondmate\n' "$mate_root" \
  >"$home/state/win-rice.meta"
payload "$mate_root/.lavish/board.html" mro1234567890abc 2026-11-30T12:20:00.000Z \
  "mate board" | run_note "$home" >/dev/null 2>&1 \
  || fail "the secondmate-root receiver exits 0"
assert_equals "0" "$(count_notes "$home")" "the primary leaves a secondmate root's boards alone"
# ... and that secondmate's own home does file its own tree's board.
own_board="$matehome/.lavish/board.html"
mkdir -p "$matehome/.lavish"
printf '<html></html>\n' >"$own_board"
payload "$own_board" mro1234567890abd 2026-11-30T12:22:00.000Z \
  "own tree board" | run_note "$matehome" >/dev/null \
  || fail "the secondmate's own home should file its board"
assert_equals "1" "$(count_notes "$matehome")" "the secondmate home files its own tree's board"
pass "boards under a secondmate home root are left to that secondmate"

# The secondmate registry's home roots are honored even without a live meta.
home=$(make_home registry)
mate_root2="$TMP_ROOT/mate-home-2"
mkdir -p "$mate_root2/.lavish"
printf '<html></html>\n' >"$mate_root2/.lavish/board.html"
printf -- '- local-mate - does local work (home: %s; scope: x; projects: ; added 2026-11-30)\n' \
  "$mate_root2" >"$home/data/secondmates.md"
payload "$mate_root2/.lavish/board.html" reg1234567890abc 2026-11-30T12:25:00.000Z \
  "registry mate board" | run_note "$home" >/dev/null 2>&1 \
  || fail "the registry receiver exits 0"
assert_equals "0" "$(count_notes "$home")" "a registry-declared secondmate root is skipped"
pass "the secondmate registry's home roots are honored"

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
printf '%s' "line one
board: /tmp/evil
accept-at: 1999-01-01T00:00:00.000Z" >/tmp/fm-lavish-forge-msg.txt
msg=$(cat /tmp/fm-lavish-forge-msg.txt; printf .); msg=${msg%.}
payload "$board" forge1234567890ab 2026-11-30T12:00:00.000Z "$msg" \
  | run_note "$home" >/dev/null || fail "the forged payload should still file"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_equals "1" "$(note_body "$note" | grep -c '^board: ' || true)" \
  "exactly one unprefixed board line exists"
assert_grep "board: $board" "$note" "the unprefixed board line is the real board"
assert_no_grep "^accept-at: 1999" "$note" "a captain line cannot forge the accept time"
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

session_json() {  # <board> <key> <status> <last-chat-at> <prompts-json>
  python3 - "$@" <<'PY'
import json, sys
board, key, status, chat_at = sys.argv[1:5]
prompts = json.loads(sys.argv[5])
print(json.dumps({
    key: {
        "file": board,
        "key": key,
        "status": status,
        "ended_by": "user" if status == "ended" else None,
        "updated_at": chat_at,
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
write_state "$statedir" "$(session_json "$board" old1234567890abcd ended 2026-10-04T23:05:33.406Z "$PROMPTS")"
printf '2026-11-30T00:00:00Z\n' >"$home/state/lavish-note-live"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the sweep should exit 0"
assert_equals "0" "$(count_notes "$home")" "pre-live stranded prompts are never re-filed"
pass "the go-live cutoff never re-files the stored backlog"

# Post-live stranded prompts are filed, with the same request-id namespace.
home=$(make_home sweep-on)
board=$(make_board "$home" live/board.html)
statedir="$TMP_ROOT/state-on"
write_state "$statedir" "$(session_json "$board" live1234567890ab ended 2026-11-30T09:00:00.000Z "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the sweep should exit 0"
assert_equals "1" "$(count_notes "$home")" "post-live stranded prompts are re-filed"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "request_id=lavish:live1234567890ab:2026-11-30T09:00:00.000Z" "$note" \
  "the sweep reuses the hook's request-id namespace"
assert_grep "> pick up these words" "$note" "the stranded words reach the note body"
assert_grep "board: $board" "$note" "the sweep note carries the board path"
# Idempotent: a second sweep files nothing new.
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the second sweep should exit 0"
assert_equals "1" "$(count_notes "$home")" "the sweep is idempotent"
pass "the sweep re-files post-live stranded prompts exactly once"

# A live poll runner owns the board: the sweep stands down.
home=$(make_home sweep-runner)
board=$(make_board "$home" runner/board.html)
statedir="$TMP_ROOT/state-runner"
write_state "$statedir" "$(session_json "$board" run1234567890abc feedback 2026-11-30T09:00:00.000Z "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
printf '%s\n' "$$" >"$home/state/procevent/$(source_id_of "$board").runner"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the sweep should exit 0"
assert_equals "0" "$(count_notes "$home")" "a live runner's board is not swept"
pass "the sweep stands down while a poll runner owns the board"

# The hook already covered the batch: the sweep replays it, never a second note.
home=$(make_home sweep-covered)
board=$(make_board "$home" covered/board.html)
statedir="$TMP_ROOT/state-covered"
write_state "$statedir" "$(session_json "$board" cov1234567890abc feedback 2026-11-30T09:00:00.000Z "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
payload "$board" cov1234567890abc 2026-11-30T09:00:00.000Z "pick up these words" \
  | run_note "$home" >/dev/null || fail "the hook-side fixture note should file"
assert_equals "1" "$(count_notes "$home")" "the hook files its note first"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the sweep should exit 0"
assert_equals "1" "$(count_notes "$home")" "a batch the hook already filed is never duplicated"
assert_equals "1" "$(count_wakes "$home")" "the replay appends no second wake"
pass "the sweep skips batches the hook already filed"

# Fresh sends are left to the hook and poll lanes.
home=$(make_home sweep-fresh)
board=$(make_board "$home" fresh/board.html)
statedir="$TMP_ROOT/state-fresh"
fresh_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)
write_state "$statedir" "$(session_json "$board" fre1234567890abc feedback "$fresh_at" "$PROMPTS")"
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
  swk1234567890abc feedback 2026-11-30T09:00:00.000Z "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the sweep should exit 0"
assert_equals "1" "$(count_notes "$home")" "a stranded worker-copy board is swept"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "> pick up these words" "$note" "the abandoned worker's words reach the note"
pass "the sweep files stranded worker-copy boards"

# A secondmate's sweep stands down for an unclaimed board (the primary owns it).
home=$(make_home sweep-mate)
printf 'win-rice\n' >"$home/.fm-secondmate-home"
stranded2="$TMP_ROOT/returned-slot-2/board.html"
mkdir -p "$(dirname "$stranded2")"
printf '<html></html>\n' >"$stranded2"
statedir="$TMP_ROOT/state-mate-sweep"
write_state "$statedir" "$(session_json "$stranded2" \
  smt1234567890abc feedback 2026-11-30T09:00:00.000Z "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
LAVISH_AXI_STATE_DIR="$statedir" FM_LAVISH_SWEEP_INTERVAL=0 run_note "$home" --sweep >/dev/null 2>&1 \
  || fail "the secondmate sweep should exit 0"
assert_equals "0" "$(count_notes "$home")" "a secondmate sweeps no unclaimed board"
pass "a secondmate's sweep stands down for unclaimed boards"

# A poll that dies after the destructive take (takeFeedback consumes the
# queued batch) still leaves the hook's note holding the full text.
home=$(make_home poll-take)
board=$(make_board "$home" poll-take/board.html)
statedir="$TMP_ROOT/state-poll-take"
write_state "$statedir" "$(session_json "$board" \
  pol1234567890abc feedback 2026-11-30T09:00:00.000Z "$PROMPTS")"
printf '2026-11-30T08:00:00Z\n' >"$home/state/lavish-note-live"
payload "$board" pol1234567890abc 2026-11-30T09:00:00.000Z "the whole batch text" \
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

fake_session_store() {  # <statedir> <board> <key>
  mkdir -p "$1"
  python3 - "$1" "$2" "$3" <<'PY'
import json, os, sys
statedir, board, key = sys.argv[1:4]
state = {"sessions": {key: {
    "file": os.path.realpath(board),
    "url": "http://127.0.0.1:4387/session/%s" % ("0" * 16),
    "status": "feedback",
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
fake_session_store "$TMP_ROOT/state-receipt" "$board" rec1234567890abc
out=$(payload "$board" rec1234567890abc 2026-11-30T12:00:00.000Z "a board message" \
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
out=$(payload "$board" rr1234567890abcde 2026-11-30T12:00:00.000Z "worker is on it" \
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

# --- the watch cycle wires the sweep when the connection is live -------------

assert_grep 'fm-lavish-note.sh" --sweep' "$ROOT/bin/fm-watch.sh" \
  "the watcher cycle calls the sweep"
assert_grep 'lavish-note-live' "$ROOT/bin/fm-watch.sh" \
  "the sweep call is gated on the go-live marker"
pass "the watcher cycle wires the gated sweep"

