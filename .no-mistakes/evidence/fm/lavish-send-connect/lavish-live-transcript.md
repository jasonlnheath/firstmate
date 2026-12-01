# Live validation: Lavish board Send -> firstmate inbox note (fm/lavish-send-connect)

Driven 2026-12-01 against the real running product: the captain's Lavish fork
(jasonlnheath/lavish-axi PR 4 head `5aa1e703`, durable feedback delivery,
built in a throwaway /tmp clone) serving a board on `127.0.0.1:4837` with
`--feedback-cmd <worktree>/bin/fm-lavish-note.sh --feedback-hook-env FM_HOME`,
and a marked lab FM_HOME (`bin/fm-lab-home.sh create`). The captain's live
Lavish server on port 4387 was never touched. Send was driven the way the
browser drives it: `POST /api/:key/prompts` with a same-origin header.

## 1. Board Send files one durable note (the connection itself)

    curl -X POST http://127.0.0.1:4837/api/5e0451d5c11453b7/prompts \
      -H 'content-type: application/json' -H 'origin: http://127.0.0.1:4837' \
      -d '{"prompts":[{"prompt":"please link the rollout paragraph to the gate run before you call this done","selector":"","tag":"message","text":""},{"prompt":"make this bigger","selector":"h1","tag":"h1","text":"Q1 release plan"}]}'
    -> {"status":"queued","pending_prompts":2, ...}

Seconds later the lab home held exactly one note (`note-send1.txt`) and one
wake: `request_id=lavish:5e0451d5c11453b7:cf53ab2a-...-e786` (session key +
the fork's stable `batch_id`), `source=lavish`, captain words `> `-quoted,
the h1 annotation kept, real board path, `accept-at` matching the chat stamp.
`lavish-axi outbox` reported `pending: 0` — the receiver exited 0 and the
outbox dropped the record.

## 2. firstmate's ack and answer land back on the board

    fm-inbox.sh drain --ack 1796136803-YJbS4q   -> acked (exit 0)
    fm-inbox.sh reply 1796136803-YJbS4q "the rollout paragraph now links the gate run - pushed as fm/lavish-send-connect"

Board conversation afterwards (`board1-chat-after-reply.json`):

    user | message | please link the rollout paragraph to the gate run ...
    user | annotation | make this bigger
    agent | fm: picked up - note 1796136803-YJbS4q
    agent | fm: the rollout paragraph now links the gate run - pushed as fm/lavish-send-connect

`state/lavish/receipt-journal.jsonl` recorded both pushes as `posted`
(`receipt-journal.jsonl`). The captain's visible surface — the review board —
shows his message, the pinned annotation, and both receipt lines
(`board-after-reply.png`, headless Chromium at 1280x1000).

## 3. Send during a total receiver outage + hard server crash is not lost

Server restarted with `--feedback-cmd /bin/false` (receiver outage), Send
accepted on a new board ("typing this from the train - do not lose it"):
no note filed; `lavish-axi outbox` showed the batch pending with
`batch_id b37a3bea-ae1a-4ffe-be24-95e63ce29c4d`, recorded before the accept
response. Server then `kill -9`ed and restarted with the real receiver:

    request_id=lavish:2de806b3433dbf44:b37a3bea-ae1a-4ffe-be24-95e63ce29c4d   (note-recovered-after-crash.txt)

— the same pre-crash batch id, exactly one note and one wake, outbox drained.
This is the intent's "send the messages at any time and KNOW they will be
read everytime" proven end to end.

## 4. Send & End renders the ended trailer

`POST .../prompts` with `"endSession":true` filed
`session: ended (ended by user)` (`note-send-and-end.txt`).

## 5. The hook never replaced the poll lane

`lavish-axi poll` on the recovered board afterwards returned
`status: feedback` with the same prompt still queued for the agent
(`poll delivery consumes the response` — the poll lane independently received
the batch the hook had already filed).

## 6. Deliberate non-claim

A payload whose board path cannot resolve (missing ancestor directory):
`fm-lavish-note: the board path does not resolve; skipping`, exit 0, no note.
A board whose file alone was deleted still files (the send is preserved).

## Targeted suites (this worktree)

    tests/fm-lavish-note.test.sh          16 ok
    tests/fm-branch-supervision.test.sh   all ok (source=lavish disposition rule present, prompt byte-stable)
    tests/fm-inbox.test.sh                all ok (incl. receipts fire only for source=tg)
    tests/fm-telegram-note.test.sh        all ok
    tests/fm-task-inbox.test.sh           all ok

Teardown: server killed, lab home and /tmp fork clone removed in the same
turn; the captain's 4387 server untouched.
