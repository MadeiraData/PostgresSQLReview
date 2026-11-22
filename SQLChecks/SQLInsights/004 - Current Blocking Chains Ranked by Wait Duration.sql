/*
    INSIGHT: Current Blocking Chains Ranked by Wait Duration

    What This Shows: Every session that is right now waiting to acquire a lock,
        paired with the session(s) actually blocking it, ranked by how long the
        wait has lasted. Up to 20 waiter/blocker pairs, longest wait first. This
        is a live, point-in-time snapshot, not a historical record.

    How To Read It: wait_seconds is the time since the waiting backend's current
        query started, used as a proxy for how long it has held that particular
        lock request - PostgreSQL does not expose a true per-lock wait-start
        timestamp. locked_object names the relation being contended when the
        wait is relation-level, otherwise it falls back to the raw lock type
        (for example transactionid or tuple). blocking_xact_seconds is the age
        of the blocker's open transaction: a large value next to a short or
        'idle in transaction' blocking_state usually means an abandoned or
        forgotten transaction is the real root cause, not the waiting query.
        When blocking_state is 'idle in transaction', blocking_query is the
        blocker's *last* statement, not what is holding the lock now - the lock
        is held simply because the transaction never committed or rolled back.
        A single blocker pid appearing against many waiting_pid rows is a
        blocking chain: fixing that one session clears every row under it.

    Recommended Actions:
        1. For the top row(s), inspect the blocking session first: if
           blocking_state is 'idle in transaction', terminate it (after
           confirming it is safe to do so) with pg_terminate_backend(blocking_pid).
        2. If the blocker is 'active', run EXPLAIN (ANALYZE, BUFFERS) on
           blocking_query to see why it is slow enough to be holding the lock
           this long.
        3. If the same blocking_pid recurs across runs, look at the
           application code path that opens that transaction - it is probably
           missing a commit/rollback, or doing DDL (which takes
           AccessExclusiveLock) during business hours.
        4. If waits are frequent and short-lived, consider setting
           lock_timeout so the application fails fast instead of queueing.

    Requires Extension : none
    Requirements : PostgreSQL 9.6+ (pg_blocking_pids()). Seeing other roles'
        query text in pg_stat_activity requires superuser or membership in
        pg_read_all_stats; without it, waiting_query/blocking_query show
        "<insufficient privilege>" for sessions owned by other roles.
    Scope : Cluster/session-level
    Topic Area : Locking and Blocking
    Row Limit : 20

    More info:
        https://www.postgresql.org/docs/current/view-pg-locks.html
        https://wiki.postgresql.org/wiki/Lock_Monitoring
*/
WITH waiting_locks AS
(
    SELECT DISTINCT ON (l.pid)
        l.pid,
        l.locktype,
        l.mode,
        l.relation
    FROM   pg_locks l
    WHERE  NOT l.granted
    ORDER  BY l.pid, l.relation
),
waiters AS
(
    SELECT
        a.pid,
        a.query_start,
        a.query                         AS waiting_query,
        pg_blocking_pids(a.pid)          AS blocker_pids
    FROM   pg_stat_activity a
    WHERE  a.pid <> pg_backend_pid()
    AND    cardinality(pg_blocking_pids(a.pid)) > 0
),
pairs AS
(
    SELECT
        w.pid                            AS waiting_pid,
        w.query_start,
        w.waiting_query,
        unnest(w.blocker_pids)           AS blocking_pid
    FROM   waiters w
),
ranked AS
(
    SELECT
        p.*,
        wl.locktype,
        wl.mode,
        wl.relation,
        b.state                          AS blocking_state,
        b.query                          AS blocking_query,
        b.xact_start                     AS blocking_xact_start,
        row_number() OVER (
            ORDER BY EXTRACT(EPOCH FROM (clock_timestamp() - p.query_start)) DESC NULLS LAST,
                     p.waiting_pid, p.blocking_pid
        )                                AS rnk
    FROM      pairs p
    LEFT JOIN waiting_locks wl ON wl.pid = p.waiting_pid
    LEFT JOIN pg_stat_activity b ON b.pid = p.blocking_pid
)
SELECT
    r.rnk::int                                                                   AS rank,
    r.waiting_pid                                                                AS waiting_pid,
    round(EXTRACT(EPOCH FROM (clock_timestamp() - r.query_start))::numeric, 1)   AS wait_seconds,
    COALESCE(r.mode, 'n/a')                                                      AS lock_mode,
    COALESCE(r.relation::regclass::text, r.locktype, 'n/a')                      AS locked_object,
    left(regexp_replace(COALESCE(r.waiting_query, ''), '\s+', ' ', 'g'), 200)    AS waiting_query,
    r.blocking_pid                                                               AS blocking_pid,
    COALESCE(r.blocking_state, 'n/a')                                            AS blocking_state,
    left(regexp_replace(COALESCE(r.blocking_query, ''), '\s+', ' ', 'g'), 200)   AS blocking_query,
    round(EXTRACT(EPOCH FROM (clock_timestamp() - r.blocking_xact_start))::numeric, 1) AS blocking_xact_seconds,
    CASE
        WHEN r.blocking_state = 'idle in transaction'
            THEN 'Blocker is idle in transaction: blocking_query is its last statement, not what is holding the lock.'
    END                                                                           AS notes
FROM   ranked r
WHERE  r.rnk <= 20

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No sessions are currently waiting on a lock held by another session.'
WHERE  NOT EXISTS (SELECT 1 FROM waiters)

ORDER BY rank;
