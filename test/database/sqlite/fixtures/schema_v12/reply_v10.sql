-- #3 v10 historical DDL and claimed, unresolved gesture.
CREATE TABLE notification_replies (
  gesture_id TEXT PRIMARY KEY NOT NULL, work_id TEXT UNIQUE NOT NULL,
  envelope_hash TEXT NOT NULL, config_hash TEXT NOT NULL, part_hash TEXT NOT NULL,
  temp_guid TEXT UNIQUE NOT NULL, row_id INTEGER NOT NULL,
  phase TEXT NOT NULL CHECK (phase IN ('prepared', 'dispatching', 'accepted', 'unconfirmed')),
  owner_epoch TEXT, accepted_guid TEXT,
  CHECK ((phase = 'prepared') = (owner_epoch IS NULL)),
  CHECK ((phase = 'accepted') = (accepted_guid IS NOT NULL))
);
INSERT INTO notification_replies VALUES (
  'gesture', 'work', 'envelope', 'config', 'part', 'temp-reply', 21, 'dispatching', 'epoch', NULL
);
PRAGMA user_version = 10;
