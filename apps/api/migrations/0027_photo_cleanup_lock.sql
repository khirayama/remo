-- The cleanup job locks a prefix before it removes images from R2, and an
-- upload under it is not recorded until the lock has expired (lib/photos.ts).
-- Without it an image uploaded again between the job's check of photo_preview
-- and its deletion would stay listed after it was gone.
CREATE TABLE photo_cleanup_lock (
  prefix TEXT PRIMARY KEY,
  locked_until INTEGER NOT NULL
);
