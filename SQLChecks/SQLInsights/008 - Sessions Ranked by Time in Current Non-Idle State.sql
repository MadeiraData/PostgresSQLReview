/*
    INSIGHT: Sessions Ranked by Time in Current Non-Idle State

    What This Shows: Every backend that is currently active, idle in a
        transaction, idle in a transaction (aborted), or otherwise not plain
        idle, ranked by how long it has held its current state - the live
        session snapshot a DBA reaches for first when a server feels slow or
        stuck, before drilling into any single query.

    How To Read It: duration_seconds is now() minus state_change, i.e. how
        long the backend has been in the state shown. A long duration on
        'active' points at a runaway or poorly-planned query (see query_text).
        A long duration on 'idle in transaction' or 'idle in transaction
        (aborted)' points at a client that opened a transaction and never
        committed or rolled back - it holds a snapshot that blocks autovacuum
        from cleaning up dead rows and can block DDL. wait_event_type /
        wait_event show what the backend is blocked on, if anything (NULL
        means it is not waiting). backend_type distinguishes an ordinary
        client backend from autovacuum workers and other background
        processes, which legitimately show up here while they work. Plain
        'idle' backends (an open connection waiting for its next command) are
        excluded on purpose - they are normal pool churn, not something to
        act on. query_text is the backend's last or currently running
        statement, whitespace-collapsed and truncated; it reflects the
        query_text visible to the connecting role (restricted without
        pg_read_all_stats).

    Recommended Actions:
        1. For long-duration 'active' rows, check the query plan (EXPLAIN) or
           pg_stat_activity directly, and consider pg_cancel_backend(pid) if
           it is truly runaway.
        2. For long-duration 'idle in transaction' rows, find the owning
           application and fix it to COMMIT or ROLLBACK promptly; consider
           setting idle_in_transaction_session_timeout as a backstop.
        3. Cross-reference high-duration pids against a lock-chain view (pid
           holding vs. waiting) to see what they are blocking, if anything.

    Requires Extension : none
    Requirements : PostgreSQL 10+ (state_change, backend_type). Seeing another
        role's query_text and client_addr needs pg_read_all_stats or
        superuser; without it, query_text is empty for other roles' rows.
    Scope : Cluster/session-level
    Topic Area : Connections and Sessions
    Row Limit : 20

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ACTIVITY-VIEW
*/
WITH sessions AS
(
    SELECT
        a.pid,
        a.datname,
        a.usename,
        a.backend_type,
        a.application_name,
        a.client_addr,
        a.state,
        a.wait_event_type,
        a.wait_event,
        a.query,
        EXTRACT(EPOCH FROM (clock_timestamp() - a.state_change))::numeric AS duration_seconds
    FROM   pg_stat_activity a
    WHERE  a.pid <> pg_backend_pid()
      AND  a.state IS NOT NULL
      AND  a.state <> 'idle'
),
ranked AS
(
    SELECT
        s.*,
        row_number() OVER (ORDER BY s.duration_seconds DESC, s.pid) AS rnk
    FROM   sessions s
)
SELECT
    r.rnk::int                                          AS rank,
    r.pid                                                AS pid,
    r.datname                                            AS database,
    r.usename                                            AS role,
    r.backend_type                                       AS backend_type,
    r.application_name                                   AS application_name,
    r.client_addr::text                                  AS client_addr,
    r.state                                               AS state,
    r.wait_event_type                                     AS wait_event_type,
    r.wait_event                                          AS wait_event,
    round(r.duration_seconds, 1)                          AS duration_seconds,
    left(regexp_replace(COALESCE(r.query, ''), '\s+', ' ', 'g'), 200) AS query_text,
    NULL::text                                            AS notes
FROM   ranked r
WHERE  r.rnk <= 20

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No sessions are currently active or idle-in-transaction: every other backend is plain idle, or this is the only connection right now.'
WHERE  NOT EXISTS (SELECT 1 FROM sessions)

ORDER BY rank;
