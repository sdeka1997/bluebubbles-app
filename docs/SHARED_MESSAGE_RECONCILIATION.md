# Shared message reconciliation

## Write inventory and target design
- Live incoming `_replaceMessage` and outgoing HTTP acceptance converge on
  `reconcileAcceptedMessage` -> store.replaceMessage -> MessageRepo.replace.
  Acceptance must not reject an entire payload on status rank.
- Direct Message.saveAsync / MessageActions.save -> SqliteMessageStore.saveMessage.
- Sync bulkSyncData -> SqliteSyncBatch._messages -> Message.merge -> MessageRepo.upsert.
- Sync helper syncMessages -> MessageRepo.upsert; direct repository upsert is also a boundary.
- UI MessagesService.updateMessage owns struct, MessageState and updateFunc (latest tile).
  MessageState web updates/notifyGuidSwap also use Message.merge.
- Outgoing failure uses replaceMessage. Retry changes to a new temp GUID.
- softDelete/restore, handle relinking, attachment flags, thread filing, bookmark SQL,
  migration/import copying are separate operations, not incoming status/content snapshots.

One domain field reconciler in Message combines independent evidence dimensions.
Same identity status: Unknown < Pending < Sent < Failed < Delivered < Read;
creation date is never a status clock. Receipts are monotonic, delivery/read clears
stale error. A mapped identity change (temp promotion/new attempt) resets evidence.
Content uses explicit dateEdited only. Older or undated inputs cannot overwrite a
known edit. At equal dates supplied fields update and absent partial fields retain;
explicit newer edits invalidate missing old formatting/history (old mention ranges
must not be applied to new text). No arrival clock or fabricated edit revision.
Newer edit with weaker status updates
content while retaining stronger status. No schema or migration changes.

The reconciler operates on scalar evidence/content only so unhydrated repository
rows can use it without touching lazy relations. Message.merge retains relation and
metadata responsibilities. Persistence boundaries apply the same reconciler under
Db.write; UI uses the same canonical stored->incoming direction rather than inverted
merge plus restoration guards. MessageState web updates now delegate directly to
MessagesService; direct state refresh and GUID-swap use the same domain policy.
ReplyHolder is not a server snapshot: its selected-part projection explicitly uses
mergeForPreview so full-message text cannot replace the selected part.

## Verification
- RED: failed-status/newer-edit acceptance returned old text; raw save/upsert lost
  failure or rolled back edited text; sync helper tied copy returned trimmed text;
  direct MessageState refresh rolled back text; GUID-swap restored temp identity;
  reply projection replaced selected-part text with whole-message text.
- GREEN: final focused command ran accepted_ui_status, shared_reconciliation,
  truthful_send_status, late_message_error, schema_v9, push_copy_store,
  sync_helper_store and outgoing_confirmed_failure tests: 292 passed.
- Full suite: 1313 passed, 1 skipped before the final reply-preview projection
  extraction. That final delta has the focused run and analyzer above, not another
  complete suite run. Final analyzer on all changed Dart files: no issues found.
- Logs: /home/swapnav/.hermes/work/shared-reconcile-{red1,red2,red3,red4,red-preview,
  full-final,final-focused,final-analyze}.log. Initial full-suite regressions were
  fixed without changing migration timestamps or weakening existing tests.

## Explicit boundaries and limits
- A single contradictory payload containing a receipt and nonzero error retains
  that error. Only prior clean delivery/read defeats a later error. This preserves
  the failure finalizer's existing clean-success requirement; choosing a new UI
  interpretation of contradictory server payloads is outside this change.
- Equal edit dates have no revision ordering beyond supplied vs missing fields.
  Reversed conflicting full snapshots at the same edit date cannot be ordered
  without additional server evidence.
- Retry coverage includes new-temp identity/reset and legacy promotion matrices;
  the complete retryFailedMessage queue/network journey needs separate coverage.
- Host dispatch tests model delayed accepted UI arrival, not observed network
  ordering. Reply preview regression is a projection unit test, not a mounted widget.
- Tests execute in /tmp/bb-shared-reconcile on Air. The shared seq1 checkout is not
  modified, and no server, schema, migration, production send or deployment is changed.
