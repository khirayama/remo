-- A cleanup row can now be bounded in time and resumed (lib/photos.ts):
-- before_ms: only objects uploaded before it are removed, so "delete
--   everything" queues one row for the user's prefix and images uploaded
--   after it survive. A single image dropped from a record's preview list is
--   queued by its key the same way. NULL removes everything under the prefix
--   (rows queued before this migration, and account deletion).
-- start_after: the last key the job has looked at, so a prefix with more
--   objects than one run handles continues where it stopped.
ALTER TABLE photo_cleanup ADD COLUMN before_ms INTEGER;
ALTER TABLE photo_cleanup ADD COLUMN start_after TEXT;
