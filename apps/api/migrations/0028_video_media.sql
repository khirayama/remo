-- Still frames and one low-resolution MP4 per backed-up video
-- (docs/VIDEO-BACKUP.md). A video is identified by its poster, the preview
-- photo_preview lists for it, and both go with it: every path that drops a
-- preview (a record's list, a deleted record, delete everything, account
-- deletion) already deletes that row and queues its R2 prefix.
CREATE TABLE video_frame (
  user_id TEXT NOT NULL,
  event_id TEXT NOT NULL,
  poster TEXT NOT NULL,
  position_ms INTEGER NOT NULL,
  digest TEXT NOT NULL,
  PRIMARY KEY (user_id, event_id, poster, position_ms),
  FOREIGN KEY (user_id, event_id, poster) REFERENCES photo_preview(user_id, event_id, digest) ON DELETE CASCADE
) WITHOUT ROWID;

CREATE TABLE video_clip (
  user_id TEXT NOT NULL,
  event_id TEXT NOT NULL,
  poster TEXT NOT NULL,
  digest TEXT NOT NULL,
  size_bytes INTEGER NOT NULL,
  duration_ms INTEGER NOT NULL,
  PRIMARY KEY (user_id, event_id, poster),
  FOREIGN KEY (user_id, event_id, poster) REFERENCES photo_preview(user_id, event_id, digest) ON DELETE CASCADE
) WITHOUT ROWID;
