/*
    INSIGHT: Current Wait Events Across Active Sessions, Ranked by Session Count

    What This Shows: A point-in-time snapshot of pg_stat_activity, restricted to
        backends currently in state = 'active' (actually executing a statement,
        not idling between client commands), grouped by (wait_event_type,
        wait_event) and ranked by how many of those active backends are stuck in
        that exact wait right now. Up to 15 groups, each with its share of all
        currently-waiting active backends and the single longest-waiting example
        in that group.

    How To Read It: This is a snapshot, not a cumulative counter - it reflects
        only the instant the query ran. The active-state filter deliberately
        excludes two normal, non-actionable sources of "waiting": idle client
        backends sitting on Client/ClientRead between commands (every connection
        in a pool looks like this), and the server's permanent background workers
        (checkpointer, bgwriter, walwriter, autovacuum launcher, logical
        replication launcher), whose Activity-type waits are just their resting
        loop. What remains is backends mid-statement and stuck. A group with a
        high waiting_backends count signals a systemic bottleneck shared by many
        sessions at once:
        wait_event_type = 'Lock' means real contention (several backends stuck
        behind the same blocker - cross-reference example_pid with pg_locks /
        pg_blocking_pids()); 'IO' means storage read/write pressure; 'LWLock'
        is internal contention, often buffer or WAL-related, usually pointing at
        a small number of very hot pages. longest_wait_seconds approximates how
        long the group's slowest backend has been in its current state
        (clock_timestamp() - state_change); for a backend that has been active
        through several different internal waits within one long statement, this
        reflects time since the statement started, not since this specific wait
        began - treat it as a lower bound, not an exact wait duration. Because a
        single sample can miss very short-lived waits, re-run a few seconds apart;
        a group that keeps reappearing is a real bottleneck, a group that appears
        once is noise. A single "nothing waiting" row is the good outcome - no
        backend is blocked on anything right now.

    Recommended Actions:
        1. For a 'Lock' group, query pg_locks / pg_blocking_pids() for
           example_pid to find the blocking session, then decide whether to wait,
           terminate it, or add a lock_timeout.
        2. For a large 'IO' group, check storage latency/throughput and whether
           shared_buffers and effective_cache_size are sized for the workload.
        3. For a large 'LWLock' group, look for a small number of very hot rows
           or pages (frequent updates to the same buffer) or heavy WAL write
           concurrency.
        4. Re-sample a few times over a minute; treat a group that persists
           across samples as the priority, not a one-off.
        5. Use example_pid / example_query to match the wait back to an
           application code path or client.

    Requires Extension : none
    Requirements : PostgreSQL 10+ (wait_event_type/wait_event populated for all
        backend types). Seeing other roles' sessions and query text needs
        pg_read_all_stats (or superuser); without it, only your own backend is
        visible.
    Scope : Cluster-level
    Topic Area : Connections and Sessions
    Row Limit : 15

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ACTIVITY-VIEW
*/
WITH waits AS
(
    SELECT
        a.pid,
        a.wait_event_type,
        a.wait_event,
        a.query,
        EXTRACT(EPOCH FROM (clock_timestamp() - a.state_change)) AS wait_seconds
    FROM   pg_stat_activity a
    WHERE  a.wait_event_type IS NOT NULL
    AND    a.state = 'active'
    AND    a.pid <> pg_backend_pid()
),
grouped AS
(
    SELECT
        w.wait_event_type,
        w.wait_event,
        count(*)                                                            AS waiting_backends,
        max(w.wait_seconds)                                                 AS longest_wait_seconds,
        (array_agg(w.pid ORDER BY w.wait_seconds DESC NULLS LAST))[1]        AS example_pid,
        (array_agg(left(regexp_replace(w.query, '\s+', ' ', 'g'), 200)
                   ORDER BY w.wait_seconds DESC NULLS LAST))[1]              AS example_query
    FROM   waits w
    GROUP  BY w.wait_event_type, w.wait_event
),
ranked AS
(
    SELECT
        g.*,
        row_number() OVER (ORDER BY g.waiting_backends DESC, g.longest_wait_seconds DESC NULLS LAST,
                            g.wait_event_type, g.wait_event)                 AS rnk,
        sum(g.waiting_backends) OVER ()                                     AS total_waiting
    FROM   grouped g
)
SELECT
    r.rnk::int                                                              AS rank,
    r.wait_event_type                                                       AS wait_event_type,
    r.wait_event                                                            AS wait_event,
    r.waiting_backends                                                      AS waiting_backends,
    round((100 * r.waiting_backends / NULLIF(r.total_waiting, 0))::numeric, 2) AS pct_of_waiting_backends,
    round(r.longest_wait_seconds::numeric, 1)                               AS longest_wait_seconds,
    r.example_pid                                                           AS example_pid,
    r.example_query                                                         AS example_query,
    CASE
        WHEN r.wait_event_type = 'Lock'
            THEN 'Lock wait: inspect pg_locks / pg_blocking_pids() for example_pid''s blocker.'
        WHEN r.wait_event_type = 'IO'
            THEN 'I/O wait: check storage latency/throughput and shared_buffers sizing.'
        WHEN r.wait_event_type = 'LWLock'
            THEN 'Internal contention: often a hot buffer or heavy WAL write concurrency.'
    END                                                                     AS notes
FROM   ranked r
WHERE  r.rnk <= 15

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No backend is currently waiting on anything: either the server is idle right now or every visible backend is running rather than blocked. Re-sample during suspected contention.'
WHERE  NOT EXISTS (SELECT 1 FROM waits)

ORDER BY rank;
