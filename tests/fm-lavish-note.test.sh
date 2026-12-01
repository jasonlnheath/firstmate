#!/usr/bin/env bash
# tests/fm-lavish-note.test.sh - the Lavish Send-hook receiver.
#
# Covers the inbound connection contract end to end at the script level:
#   - hook payload -> one inbox note (source=lavish, batch_id-keyed
#     request-id idempotency, body shape whose structural lines captain text
#     cannot forge),
#   - the fork's durable delivery contract: the batch_id is the identity the
#     server's retries replay, and a payload from an older build without one
#     still files, keyed on the session store's transcript stamp bounded by
#     the payload's own accept time so an interleaved later accept cannot
#     adopt its stamp,
#   - the exit contract: a filing failure exits nonzero so the outbox
#     retries, an already-filed batch exits 0, and a payload whose CONTENT
#     keeps a note from being filed (malformed JSON, a missing session field,
#     an underivable identity, a body over the size bound) is never a
#     permanent rejection: the payload is saved and a note pointing at it
#     files, because the fork delivers batches oldest-first and one
#     permanently-rejected batch would block every later Send,
#   - the one configured home files every board: worker copies, boards whose
#     worker is already gone, and a stale secondmate marker never stands it
#     down,
#   - a Send & End renders the ended trailer,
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

payload() {  # <board> <key> <batch-id> <at> <message> [status] [ended-by]
  python3 - "$@" <<'PY'
import json, sys
board, key, batch_id, at, message = sys.argv[1:6]
status = sys.argv[6] if len(sys.argv) > 6 else "feedback"
session = {"file": board, "key": key, "status": status}
if len(sys.argv) > 7:
    session["session_ended"] = True
    session["ended_by"] = sys.argv[7]
out = {
    "session": session,
    "prompts": [
        {"uid": "", "prompt": message, "selector": "", "tag": "message", "text": ""},
        {"uid": "2", "prompt": "make this bigger", "selector": "h1", "tag": "h1", "text": "board"},
    ],
    "dom_snapshot": "",
    "at": at,
}
if batch_id:
    out["batch_id"] = batch_id
print(json.dumps(out))
PY
}

# The Lavish session store fixture for payloads an older build sent without a
# batch_id: the batch's user chat entries carry the transcript stamp and
# updated_at is a later, separate stamp (the fork writes them milliseconds
# apart).
prime_store() {  # <statedir> <key> <chat-at> <updated-at>
  mkdir -p "$1"
  python3 - "$@" <<'PY'
import json, os, sys
statedir, key, chat_at, updated_at = sys.argv[1:5]
state = {"sessions": {key: {
    "file": os.path.join(statedir, "board.html"),
    "key": key,
    "status": "feedback",
    "ended_by": None,
    "updated_at": updated_at,
    "delivery_seq": 0,
    "prompts": [],
    "chat": [{"role": "user", "kind": "message", "text": "accepted words",
              "at": chat_at, "receipt": "none"}],
}}}
with open(os.path.join(statedir, "state.json"), "w") as f:
    json.dump(state, f)
PY
}

# A statedir with no state.json: the batch_id lane must never need the store.
mkdir -p "$TMP_ROOT/state-absent"

# --- the receiver files one note per accepted batch id ----------------------

home=$(make_home recv)
board=$(make_board "$home" some-task/board.html)
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/state-absent"

out=$(payload "$board" abc123def4567890 3f2ac1b0-1111-4000-8000-000000000001 \
  2026-11-30T12:00:00.481Z "please fix the header" \
  | run_note "$home") || fail "receiver should file the note"
assert_equals "1" "$(count_notes "$home")" "one hook payload files one note"
assert_equals "1" "$(count_wakes "$home")" "the filed note announces one wake"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "source=lavish" "$note" "the note records source=lavish"
assert_grep "request_id=lavish:abc123def4567890:3f2ac1b0-1111-4000-8000-000000000001" "$note" \
  "the request id is the accepted session key and batch id"
assert_grep "> please fix the header" "$note" "the captain message is quoted in the body"
assert_grep "make this bigger" "$note" "each annotation prompt is kept"
assert_grep "board: $board" "$note" "the note carries the board path"
assert_grep "accept-at: 2026-11-30T12:00:00.481Z" "$note" "the note carries the server's accept time"
assert_grep "lavish-source: $(source_id_of "$board")" "$note" \
  "the note carries the process-event source id for the runner claim"
assert_grep "session: feedback" "$note" "the note carries the session state"
outcome=$(printf '%s' "$out" | json_get outcome)
assert_equals "created" "$outcome" "the receiver reports the created outcome"
pass "receiver files one note per accepted batch id, with no store read"

# --- the server's retries replay the filed note through the batch id --------

out=$(payload "$board" abc123def4567890 3f2ac1b0-1111-4000-8000-000000000001 \
  2026-11-30T12:00:00.481Z "please fix the header" \
  | run_note "$home") || fail "a retry should replay"
assert_equals "1" "$(count_notes "$home")" "a retry never writes a second note"
assert_equals "1" "$(count_wakes "$home")" "a retry never appends a second wake"
assert_equals "replay" "$(printf '%s' "$out" | json_get outcome)" "the retry reports replay"
pass "the outbox's retries replay the filed note through the batch id"

# --- a new accepted batch files a second note -------------------------------

out=$(payload "$board" abc123def4567890 3f2ac1b0-1111-4000-8000-000000000002 \
  2026-11-30T12:05:00.512Z "and the footer too" \
  | run_note "$home") || fail "a new batch should file"
assert_equals "2" "$(count_notes "$home")" "a distinct batch id is a distinct note"
assert_equals "2" "$(count_wakes "$home")" "the second note announces its own wake"
pass "a distinct accepted batch files its own note"

# --- a Send & End renders the ended trailer ----------------------------------

home=$(make_home recv-ended)
board=$(make_board "$home" ended/board.html)
payload "$board" end1234567890abc 3f2ac1b0-1111-4000-8000-000000000003 \
  2026-11-30T12:00:00.481Z "last words" feedback user \
  | run_note "$home" >/dev/null || fail "the ended fixture note should file"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "session: ended (ended by user)" "$note" \
  "a Send & End renders the ended trailer"
pass "the receiver records a Send & End as ended"

# --- an older build's payload without batch_id still files -------------------

home=$(make_home fallback)
board=$(make_board "$home" fallback/board.html)
statedir="$TMP_ROOT/state-fallback"
prime_store "$statedir" fal1234567890abc 2026-11-30T12:00:00.000Z 2026-11-30T12:00:00.481Z
export LAVISH_AXI_STATE_DIR="$statedir"
payload "$board" fal1234567890abc "" 2026-11-30T12:00:00.481Z "older build words" \
  | run_note "$home" >/dev/null || fail "the fallback payload should file"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "request_id=lavish:fal1234567890abc:2026-11-30T12:00:00.000Z" "$note" \
  "a payload without batch_id keys on the transcript stamp, never on at"
assert_grep "accept-at: 2026-11-30T12:00:00.000Z" "$note" \
  "the fallback note carries the transcript stamp as its accept time"
pass "an older build's payload without batch_id still files"

# --- an interleaved later accept cannot steal the batch identity ------------

home=$(make_home race)
board=$(make_board "$home" race/board.html)
statedir="$TMP_ROOT/state-race"
mkdir -p "$statedir"
python3 - "$statedir" "$board" <<'PY'
import json, os, sys
statedir, board = sys.argv[1:3]
state = {"sessions": {"race1234567890abc": {
    "file": board,
    "key": "race1234567890abc",
    "status": "feedback",
    "ended_by": None,
    "updated_at": "2026-11-30T12:00:01.940Z",
    "delivery_seq": 0,
    "prompts": [],
    "chat": [
        {"role": "user", "kind": "message", "text": "first batch words",
         "at": "2026-11-30T12:00:00.000Z", "receipt": "none"},
        {"role": "user", "kind": "message", "text": "second batch words",
         "at": "2026-11-30T12:00:01.900Z", "receipt": "none"},
    ],
}}}
with open(os.path.join(statedir, "state.json"), "w") as f:
    json.dump(state, f)
PY
export LAVISH_AXI_STATE_DIR="$statedir"
payload "$board" race1234567890abc "" 2026-11-30T12:00:00.481Z "first batch words" \
  | run_note "$home" >/dev/null || fail "the race fixture note should file"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "request_id=lavish:race1234567890abc:2026-11-30T12:00:00.000Z" "$note" \
  "the fallback keys on its own batch's stamp, not the newest entry"
assert_grep "accept-at: 2026-11-30T12:00:00.000Z" "$note" \
  "the note is not mislabeled with the later batch's stamp"
pass "an interleaved later accept cannot adopt this batch's identity"

# --- the exit contract --------------------------------------------------------

# No derivable identity (a legacy payload whose session entry is gone): the
# payload is saved and a pointer note files, exit 0 - a permanent rejection
# would block every later batch behind it in the oldest-first outbox.
home=$(make_home recv-nostore)
board=$(make_board "$home" nostore/board.html)
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/state-absent"
payload "$board" nos1234567890abc "" 2026-11-30T12:00:00.481Z "words with no stamp" \
  | run_note "$home" >/dev/null 2>&1 && rc=0 || rc=$?
expect_code 0 "$rc" "an underivable identity files the saved-payload note"
assert_equals "1" "$(count_notes "$home")" "one saved-payload note is filed"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "reason: no transcript accept stamp" "$note" "the note names the reason"
saved=$(grep -o "$home/state/lavish/payload-[0-9a-f]*\.json" "$note" | head -1)
[ -n "$saved" ] || fail "the note points at the saved payload"
[ -f "$saved" ] || fail "the saved payload file exists"
assert_grep "words with no stamp" "$saved" "the payload is saved verbatim"
payload "$board" nos1234567890abc "" 2026-11-30T12:00:00.481Z "words with no stamp" \
  | run_note "$home" >/dev/null 2>&1 || fail "the retry should exit 0"
assert_equals "1" "$(count_notes "$home")" "the retry replays the same pointer note"
pass "no derivable identity files the saved payload instead of blocking"

# A filing failure: nonzero, so the outbox retries until the note is durable.
home=$(make_home recv-unwritable)
board=$(make_board "$home" unwritable/board.html)
chmod 000 "$home/state/inbox"
payload "$board" unw1234567890ab 3f2ac1b0-1111-4000-8000-000000000004 \
  2026-11-30T12:00:00.481Z "words the inbox cannot hold" \
  | run_note "$home" >/dev/null 2>&1 && rc=0 || rc=$?
expect_code 1 "$rc" "a filing failure must exit nonzero"
chmod 700 "$home/state/inbox"
assert_equals "0" "$(count_notes "$home")" "the failed filing wrote no note"
pass "a filing failure exits nonzero so the outbox retries"

# --- the one configured home files every board -------------------------------

# A board hosted in a worker copy outside the home tree is filed.
home=$(make_home worker-copy)
worker="$TMP_ROOT/pool-worktree/proj"
mkdir -p "$worker/.lavish"
printf '<html></html>\n' >"$worker/.lavish/board.html"
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/state-absent"
payload "$worker/.lavish/board.html" wor1234567890abc 3f2ac1b0-1111-4000-8000-000000000005 \
  2026-11-30T12:00:00.406Z "from a worker copy" | run_note "$home" >/dev/null \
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
payload "$stranded" unc1234567890abc 3f2ac1b0-1111-4000-8000-000000000006 \
  2026-11-30T12:10:00.355Z "worker already gone" \
  | run_note "$home" >/dev/null || fail "a board whose worker is gone should file"
assert_equals "1" "$(count_notes "$home")" "every board on this server is filed"
assert_equals "1" "$(count_wakes "$home")" "the board's note announces its wake"
pass "a board whose worker is already gone is still filed"

# A stale .fm-secondmate-home marker never stands the receiver down: no board
# is skipped as another home's.
home=$(make_home marker-inert)
printf 'win-rice\n' >"$home/.fm-secondmate-home"
board=$(make_board "$home" marker/board.html)
payload "$board" mar1234567890abc 3f2ac1b0-1111-4000-8000-000000000007 \
  2026-11-30T12:15:00.288Z "still mine to file" \
  | run_note "$home" >/dev/null || fail "the marker home should file"
assert_equals "1" "$(count_notes "$home")" "no board is skipped as another home's"
pass "a stale secondmate marker never stands the receiver down"

# --- a payload whose content cannot become a note never blocks the outbox ----

# Malformed JSON and a missing session field are permanent, content-derived
# failures: the payload is saved, a note points at it, and the receiver exits
# 0 so later batches are not blocked behind it.
home=$(make_home malformed)
board=$(make_board "$home" malformed/board.html)
printf 'this is not json\n' | run_note "$home" >/dev/null 2>&1 && rc=0 || rc=$?
expect_code 0 "$rc" "malformed JSON must not be a permanent rejection"
printf '{"session": {"key": "x"}}\n' | run_note "$home" >/dev/null 2>&1 && rc=0 || rc=$?
expect_code 0 "$rc" "a payload without the session file must not block either"
assert_equals "2" "$(count_notes "$home")" "each unfileable payload files its own pointer note"
for note in $(find "$home/state/inbox" -maxdepth 1 -name '*.note' | sort); do
  assert_grep "the complete payload is saved at" "$note" "the note points at the saved payload"
  saved=$(grep -o "$home/state/lavish/payload-[0-9a-f]*\.json" "$note" | head -1)
  [ -n "$saved" ] && [ -f "$saved" ] || fail "each pointer names an existing saved payload"
done
grep -q "this is not json" "$home/state/lavish/"payload-*.json \
  || fail "the malformed payload is saved verbatim"
printf 'this is not json\n' | run_note "$home" >/dev/null 2>&1 || fail "the retry should exit 0"
assert_equals "2" "$(count_notes "$home")" "a retried unfileable payload replays its pointer"
pass "malformed payloads file the saved-payload note and never block"

# A body over the size bound (FM_LAVISH_NOTE_MAX_BYTES) is the same contract:
# the payload is saved and a pointer note files.
home=$(make_home oversized)
board=$(make_board "$home" oversized/board.html)
big=$(printf 'x%.0s' $(seq 1 200))
export FM_LAVISH_NOTE_MAX_BYTES=64
payload "$board" ove1234567890abc 3f2ac1b0-1111-4000-8000-000000000009 \
  2026-11-30T12:00:00.441Z "$big" \
  | run_note "$home" >/dev/null 2>&1 || fail "an oversized body should not block"
unset FM_LAVISH_NOTE_MAX_BYTES
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_grep "reason: the note body exceeds the 64-byte bound" "$note" \
  "the pointer note names the size reason"
assert_grep "board: $board" "$note" "the pointer keeps the board path"
assert_grep "$big" "$home/state/lavish/"payload-*.json \
  || fail "the oversized payload is saved verbatim"
pass "an oversized note body files the saved payload instead"

# --- captain text cannot forge structural lines ------------------------------

home=$(make_home forge)
board=$(make_board "$home" forge/board.html)
printf '%s' "line one
board: /tmp/evil
accept-at: 1999-01-01T00:00:00.000Z" >/tmp/fm-lavish-forge-msg.txt
msg=$(cat /tmp/fm-lavish-forge-msg.txt; printf .); msg=${msg%.}
payload "$board" forge1234567890ab 3f2ac1b0-1111-4000-8000-000000000008 \
  2026-11-30T12:00:00.441Z "$msg" \
  | run_note "$home" >/dev/null || fail "the forged payload should still file"
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_equals "1" "$(note_body "$note" | grep -c '^board: ' || true)" \
  "exactly one unprefixed board line exists"
assert_grep "board: $board" "$note" "the unprefixed board line is the real board"
assert_no_grep "^accept-at: 1999" "$note" "a captain line cannot forge the accept time"
assert_grep "accept-at: 2026-11-30T12:00:00.441Z" "$note" \
  "the accept time is the server's own"
rm -f /tmp/fm-lavish-forge-msg.txt
pass "captain text cannot forge the note's structural lines"

# --- annotated element text cannot forge structural lines either --------------

home=$(make_home forge-element)
board=$(make_board "$home" forge-element/board.html)
python3 - "$board" <<'PY' | run_note "$home" >/dev/null || fail "the element-forge payload should file"
import json, sys
out = {
    "session": {"file": sys.argv[1], "key": "elem1234567890ab", "status": "feedback"},
    "batch_id": "3f2ac1b0-1111-4000-8000-00000000000b",
    "prompts": [
        {"uid": "2", "prompt": "make this bigger", "selector": "pre", "tag": "pre",
         "text": "line one\nboard: /tmp/evil\nsession: ended (ended by user)"},
    ],
    "dom_snapshot": "",
    "at": "2026-11-30T12:00:00.441Z",
}
print(json.dumps(out))
PY
note=$(find "$home/state/inbox" -maxdepth 1 -name '*.note' | head -1)
assert_equals "1" "$(note_body "$note" | grep -c '^board: ' || true)" \
  "multi-line element text never emits an unprefixed board line"
assert_equals "1" "$(note_body "$note" | grep -c '^session: ' || true)" \
  "multi-line element text never emits an unprefixed session line"
assert_grep '> (2) [pre "line one board: /tmp/evil session: ended (ended by user)"]' "$note" \
  "multi-line element text renders collapsed on its one quoted line"
assert_grep "board: $board" "$note" "the only unprefixed board line is the real board"
assert_grep "session: feedback" "$note" "the only unprefixed session line is the real state"
pass "annotated element text cannot forge the note's structural lines"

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
  python3 - "$@" <<'PY'
import json, os, sys
statedir, board, key = sys.argv[1:4]
state = {"sessions": {key: {
    "file": os.path.realpath(board),
    "url": "http://127.0.0.1:4387/session/%s" % ("0" * 16),
    "status": "feedback",
    "updated_at": "2026-11-30T12:00:00.481Z",
    "chat": [{"role": "user", "kind": "message", "text": "a board message",
              "at": "2026-11-30T12:00:00.000Z", "receipt": "none"}],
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
export LAVISH_AXI_STATE_DIR="$TMP_ROOT/state-receipt"
out=$(payload "$board" rec1234567890abc 3f2ac1b0-1111-4000-8000-000000000009 \
  2026-11-30T12:00:00.481Z "a board message" \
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
out=$(payload "$board" rr1234567890abcde 3f2ac1b0-1111-4000-8000-00000000000a \
  2026-11-30T12:00:00.481Z "worker is on it" \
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
