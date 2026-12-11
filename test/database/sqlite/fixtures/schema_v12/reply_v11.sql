-- Apply atop reply_v10.sql. #3 v11 adds a claimed origin and permanent owner.
ALTER TABLE notification_replies ADD COLUMN claimed_origin_guid TEXT;
ALTER TABLE notification_replies ADD COLUMN permanent_guid TEXT;
ALTER TABLE notification_replies ADD COLUMN permanent_row_id INTEGER;
CREATE UNIQUE INDEX notification_reply_permanent_owner ON notification_replies (permanent_guid);
UPDATE notification_replies SET claimed_origin_guid = 'fixture-chat', permanent_guid = 'permanent-reply',
  permanent_row_id = 22;
PRAGMA user_version = 11;
