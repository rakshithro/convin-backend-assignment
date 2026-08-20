# SOLUTION.md

## What was broken, and why

**1. Duplicate call records and inflated account stats.**
`Ingest` checked `EventExists` and then called `InsertEvent` as two separate
steps, and the `events` table only had a non-unique index on `event_id`.
Under concurrent redelivery (which the provider explicitly does), two
requests for the same `event_id` could both see "not seen yet" before either
had inserted, so both would proceed to insert a row and increment
`account_stats`. This is a classic check-then-act race, and nothing in the
schema stopped it. The existing `TestDuplicateDeliveryIsIgnored` test only
sends deliveries sequentially, so it never exercised the race.

**2. Recordings never marked processed, with nothing in the logs.**
`Ingest` spawned `processRecording` in a goroutine using the *request's*
context (`r.Context()`). `net/http` cancels that context the instant the
handler returns — which happens right after the goroutine is launched — so
`MarkRecordingProcessed` almost always failed with `context canceled`. The
error was swallowed by a `// TODO: handle`, so it never surfaced anywhere.

**3. In-flight work disappearing on deploy.**
The background goroutine wasn't tracked by anything. `srv.Shutdown()` only
waits for HTTP handlers to return, not for work they spawned, so on SIGTERM
the process could exit mid-recording-processing.

**4. Unsynchronized map writes in the stats cache.**
`stats.Cache.Record` mutated the map without taking `c.mu`, while `Get` took
an `RLock`. That's a data race (`go test -race` catches it), and a second,
independent way for account totals to end up wrong under concurrent traffic.

## Deduplication strategy

I made `InsertEvent` do `INSERT INTO events (...) VALUES (...) ON CONFLICT
(event_id) DO NOTHING`, backed by a real `UNIQUE` constraint on `event_id`
(migration `002_dedupe_events.sql`), and return whether a row was actually
inserted. `Ingest` uses that boolean as the single, atomic dedupe check,
replacing the old exists-then-insert pair.

I considered a Redis-based approach (`SETNX event_id`) instead, since Redis
is already wired up and unused. I didn't use it as the primary mechanism:

- **Redis alone isn't durable.** A key with a TTL can expire and let a very
  late redelivery through; a key without a TTL grows the keyspace forever
  for something Postgres already needs to store anyway (the `events` table
  *is* the durable record of what we've seen).
- **Two systems agreeing is harder than one being right.** If the Redis
  `SETNX` succeeds but the subsequent Postgres insert fails (or the process
  crashes in between), the event is marked "seen" in Redis but never
  actually landed — a redelivery would then be silently dropped instead of
  processed. A single atomic `INSERT ... ON CONFLICT` in the same database
  that holds the row can't get out of sync with itself.
- Postgres's unique constraint is enforced by the database regardless of
  which process or how many concurrent connections are writing, which is
  exactly the guarantee needed here.

Redis would be a reasonable *addition* for reducing DB load at very high
throughput — see below.

## What I'd change for 10,000 webhooks/second

- **Front the uniqueness check with Redis.** Use `SET event_id NX EX <ttl>`
  as a fast pre-check to reject obvious duplicates before touching Postgres,
  keeping Postgres's unique constraint as the durable source of truth for
  correctness (belt-and-suspenders, not a replacement).
- **Batch the writes.** `InsertEvent`, `UpsertCall`, and
  `IncrementAccountStats` are three round trips per event; at 10k/s that's
  30k+ queries/s. I'd batch inserts (e.g. `COPY` or multi-row `INSERT`) and
  move `account_stats` to a periodic aggregation job (or a Redis counter
  flushed to Postgres) rather than an `UPDATE` per event.
- **Move off per-event goroutines.** Unbounded `go func()` per request has no
  backpressure — at 10k/s a slow downstream recording fetch would pile up
  goroutines unboundedly. I'd push recording jobs onto a real queue (e.g. a
  Postgres-backed job table, Redis Streams, or a message broker) consumed by
  a bounded worker pool, so back-pressure is explicit instead of implicit in
  goroutine count.
- **Partition `account_stats` writes** or move them to something built for
  high-frequency counters (Redis `INCR`, flushed periodically) since a single
  hot row per account under `UPDATE ... SET x = x + 1` will serialize writes
  for busy accounts.
