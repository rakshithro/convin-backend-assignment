-- The original index on event_id was non-unique, so nothing stopped two
-- concurrent redeliveries of the same event from both being inserted.
-- Idempotency has to be enforced by the database, not by an
-- application-level check-then-insert (which races).
DROP INDEX IF EXISTS idx_events_event_id;
ALTER TABLE events ADD CONSTRAINT events_event_id_key UNIQUE (event_id);
