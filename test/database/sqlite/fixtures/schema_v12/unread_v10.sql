-- #15 v10 records independent live unread authority, not inferred from history.
CREATE TABLE live_unread_arrivals (
  chat_id INTEGER NOT NULL PRIMARY KEY REFERENCES chats(id) ON DELETE CASCADE,
  message_id INTEGER NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
  message_guid TEXT NOT NULL, generation TEXT NOT NULL
);
CREATE INDEX live_unread_arrivals_message ON live_unread_arrivals(message_id);
INSERT INTO live_unread_arrivals VALUES (10, 20, 'incoming', 'generation-v10');
PRAGMA user_version = 10;
