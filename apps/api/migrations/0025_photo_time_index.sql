-- The MCP timeline tools read the live photo records of one local day at a
-- time, and list_stays does it for every day of up to 31 days. Without an
-- index each day scans all of a user's rows. This partial index covers only
-- the rows those queries return, so the always-hot location upserts do not
-- maintain an index they never read.
CREATE INDEX IF NOT EXISTS life_event_photo_time_idx
  ON life_event(user_id, started_at)
  WHERE source = 'photo' AND deleted_at IS NULL;
