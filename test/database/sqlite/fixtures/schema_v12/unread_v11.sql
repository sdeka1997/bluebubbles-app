-- Apply atop unread_v10.sql. Earlier Apple cutoff coexists with newer live arrival.
CREATE TABLE apple_read_cutoffs (
  chat_id INTEGER NOT NULL PRIMARY KEY REFERENCES chats(id) ON DELETE CASCADE,
  read_at_us INTEGER NOT NULL
);
INSERT INTO apple_read_cutoffs VALUES (10, 50);
PRAGMA user_version = 11;
