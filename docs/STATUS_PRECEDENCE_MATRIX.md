# Accepted-copy status precedence

## Evidence, not an invented status clock

Source inspected on the build host:
- Server `packages/server/src/server/databases/imessage/entity/Message.ts:183-189`
  maps `dateCreated` to Apple's `message.date`; `isSent` maps separately to
  `is_sent` (287-293). The serializer emits those values separately, not a
  status-revision timestamp (`MessageSerializer.ts:165-170`).
- Client `MessagesService.retryFailedMessage` generates a new temporary GUID,
  clears error/receipt state, deletes the old row and saves the new attempt.
  `Message.generateTempGuid` clears nullable Apple send evidence.

These sources provide no guarantee that a larger dateCreated is a newer status
revision for the same GUID. They establish the client's explicit retry identity
boundary, not a universal proof that every Apple/platform retry uses a fresh GUID.
An Apple-side same-GUID reset cannot be distinguished from stale pending with
this protocol. Supporting it would require explicit attempt/revision evidence;
we do not infer one from creation time or error=0.

## Policy

For one real GUID, status evidence advances in this order:

`Unknown < explicit Pending < Sent < Failed < Delivered < Read`

- Sent means explicit Apple isSent=true, not delivery. A failure can override it.
- Delivery (boolean or timestamp) / read beats a failure. A plain zero-error echo
  does not recover an unconfirmed failure.
- Creation-date differences, including older explicit evidence, do not change
  this status precedence. Creation time is never rewritten to carry a revision.
- Missing/null isSent preserves real-row evidence. Temp-to-real promotion drops
  local temp evidence and preserves accepted null as Unknown.
- A new temporary GUID is an explicit new attempt and resets local evidence.
- Content acceptance still uses existing content/date comparisons and gap checks.
  Repository replacement chooses status independently, so a newer edit cannot
  regress send status. A status upgrade with an older/missing edit date cannot
  replace already-edited text, attributed body, summary, or edit date.

`Message.hasNewerSendEvidenceThan` is shared by persistence and UI dispatch.
`MessageRepo.replace` preserves stronger same-GUID status even when a write was
accepted for content. `reconcileAcceptedMessage` still returns hydrated SQLite
state under the existing write transaction; no schema or creation-date changes.

## Regression coverage and limits

`accepted_ui_status_test.dart` exercises every directed pair of Unknown, Pending,
Sent, Failed, boolean delivery, dated delivery and dated read at older/equal/newer
creation times through **actual reconcileAcceptedMessage -> SQLite readback ->
actual MessagesService struct -> MessageState/reactive flags -> ChatState latest
message -> callback**. Each pair replays its original snapshot and checks that
accepted evidence cannot be undone. It compares persisted nullable isSent and
creation timestamps as well as status, not just UI indicators.

It also retains all temp-promotion combinations (local null/false/true), explicit
new-temp resets, accepted-null, partial-field and late-dispatch tests. Separate
content tests cover newer edit/weaker status and stale edit/stronger status.
The low-level repository test now expects a late failure not to replace read
confirmation, rather than expecting error=22 on an already-read message.

These are real SQLite and UI **state-model** tests; they are not rendered
bubble/chat-list widget, Apple database mutation, or network ordering proof.
Missing and null collapse to one nullable model value; wire parsing coverage
remains in truthful_send_status_test.dart.

Evidence logs on halo under `work/`:
- `status-order-red.log`: newer false over stored true reproduces DB/UI mismatch.
- `status-order-content-red.log`: status upgrade reproduced stale edit rollback.
- `status-order-green.log`: 240 tests passed (matrix, repository, push-copy suites).
- `status-order-lifecycle-green.log`: 27 send-lifecycle, late-error and schema-v9 tests passed.
- `status-order-analyze.log`: no analyzer issues in the four changed Dart files.
- `status-order-final-full.log`: six-minute cap interrupted the run at +1142 ~1,
  with no reported assertion failures; this is NOT a complete suite pass.
- `status-order-postfix-full-rerun.log`: longer-capped full rerun handed to the
  coordinator as process `proc_06cc2140561d`; inspect its eventual exit/result.

All work is local; no deployment, release, message send, or production DB access.
