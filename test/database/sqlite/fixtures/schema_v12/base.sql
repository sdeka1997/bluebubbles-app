-- Synthetic existing rows on the published v9 common schema.
INSERT INTO chats (id, guid, has_unread_message) VALUES (10, 'fixture-chat', 1);
INSERT INTO messages (
  id, guid, chat_id, apple_chat_guid, text, date_created_us, sort_at_us, is_from_me,
  has_attachments, has_reactions, error, has_apple_payload_data, was_delivered_quietly,
  did_notify_recipient, is_bookmarked, is_delivered, has_effect_played, is_sent
) VALUES (20, 'incoming', 10, 'fixture-chat', 'history', 100, 100, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, NULL);
INSERT INTO messages (
  id, guid, chat_id, apple_chat_guid, text, date_created_us, sort_at_us, is_from_me,
  has_attachments, has_reactions, error, has_apple_payload_data, was_delivered_quietly,
  did_notify_recipient, is_bookmarked, is_delivered, has_effect_played, is_sent
) VALUES (21, 'temp-reply', 10, 'fixture-chat', 'reply', 101, 101, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0);
INSERT INTO messages (
  id, guid, chat_id, apple_chat_guid, text, date_created_us, sort_at_us, is_from_me,
  has_attachments, has_reactions, error, has_apple_payload_data, was_delivered_quietly,
  did_notify_recipient, is_bookmarked, is_delivered, has_effect_played, is_sent
) VALUES (22, 'permanent-reply', 10, 'fixture-chat', 'accepted reply', 102, 102, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1);
PRAGMA user_version = 9;
