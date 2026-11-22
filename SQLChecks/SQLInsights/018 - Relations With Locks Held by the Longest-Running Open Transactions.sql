/*
    INSIGHT: Relations With Locks Held by the Longest-Running Open Transactions

    What This Shows: The 10 (relation, session) pairs in the current database
        where a session holds a granted relation-level lock and its open
        transaction has been running the longest, ranked by transaction age.
        Each row shows the single most restrictive lock mode that session holds
        on that relation, and how many other sessions are currently waiting on
        a conflicting lock on the same relation.

    How To Read It: xact_age_seconds is how long the holder's transaction has
        been open (now() - xact_start), not how long the lock itself has been
        held - PostgreSQL does not record a per-lock grant timestamp, so
        transaction age is the standard proxy (see More Info). A long xact_age
        on a row with waiters_blocked = 0 is latent risk: nobody is stuck yet,
        but the open transaction is holding back VACUUM's cleanup horizon on
        that relation (see check "Long Running Transactions") and could start
        blocking the moment a conflicting statement arrives. waiters_blocked > 0
        means that is already happening now. lock_mode is the strongest mode
        the session holds, not every mode it holds (a session commonly holds
        AccessShareLock plus a stronger mode from an UPDATE/DELETE in the same
        transaction; only the strongest is shown per row). query_text is the
        session's current statement, which may differ from the statement that
        originally acquired the lock if the transaction has moved on. Only
        relations in non-system schemas are shown, and only locks in the
        current database (pg_locks is cluster-wide, pg_class/pg_namespace are
        resolved per-database). "Relation" covers anything with a pg_class
        entry, not just tables: a single UPDATE/DELETE takes a lock on both
        the table and each index it touches, so one busy statement commonly
        appears as two or more adjacent rows (table and its indexes) with the
        same pid and age. This is a live, point-in-time snapshot, not a
        cumulative counter - re-run during an incident to track exposure as it
        changes.

    Recommended Actions:
        1. For rows with waiters_blocked > 0, treat as an active incident: use
           pg_blocking_pids(waiter_pid) against pg_stat_activity to see exactly
           who is stuck, and decide whether to let the holder finish, or cancel
           it with pg_cancel_backend(holding_pid) / terminate with
           pg_terminate_backend(holding_pid).
        2. For rows with a large xact_age_seconds and waiters_blocked = 0,
           contact the owner of application_name/role before it becomes a
           blocking incident - check whether the session is "idle in
           transaction" and safe to roll back.
        3. Recurring offenders on the same relation point at a missing
           idle_in_transaction_session_timeout / statement_timeout, or an
           application pattern that opens a transaction and then waits on
           something outside the database.
        4. Cross-check with autovacuum/bloat insights for this relation - a
           persistent old transaction here is a likely root cause of rising
           dead-tuple counts elsewhere in the report.

    Requires Extension : none
    Requirements : PostgreSQL 9.2+. Seeing other roles' query_text requires
        pg_read_all_stats membership or superuser; otherwise it reads NULL for
        sessions owned by other roles (track_activity_query_size controls how
        much of it is captured).
    Scope : Database-level
    Topic Area : Locking and Blocking
    Row Limit : 10

    More info:
        https://wiki.postgresql.org/wiki/Lock_Monitoring
        https://www.postgresql.org/docs/current/view-pg-locks.html
        https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ACTIVITY-VIEW
*/
WITH mode_rank (lock_mode, mode_strength) AS
(
    VALUES
        ('AccessShareLock',          1),
        ('RowShareLock',             2),
        ('RowExclusiveLock',         3),
        ('ShareUpdateExclusiveLock', 4),
        ('ShareLock',                5),
        ('ShareRowExclusiveLock',    6),
        ('ExclusiveLock',            7),
        ('AccessExclusiveLock',      8)
),
held AS
(
    SELECT
        l.relation,
        l.pid,
        l.mode,
        a.usename,
        a.application_name,
        a.state,
        a.xact_start,
        a.query
    FROM   pg_locks l
    JOIN   pg_stat_activity a ON a.pid = l.pid
    WHERE  l.granted
      AND  l.locktype = 'relation'
      AND  l.database = (SELECT oid FROM pg_database WHERE datname = current_database())
      AND  a.xact_start IS NOT NULL
      AND  a.pid <> pg_backend_pid()
),
strongest AS
(
    SELECT
        h.relation,
        h.pid,
        h.usename,
        h.application_name,
        h.state,
        h.xact_start,
        h.query,
        h.mode,
        row_number() OVER (PARTITION BY h.relation, h.pid ORDER BY mr.mode_strength DESC NULLS LAST) AS mode_rn
    FROM   held h
    LEFT JOIN mode_rank mr ON mr.lock_mode = h.mode
),
waiters AS
(
    SELECT
        w.relation,
        count(DISTINCT w.pid) AS waiters_blocked
    FROM   pg_locks w
    WHERE  NOT w.granted
      AND  w.locktype = 'relation'
      AND  w.database = (SELECT oid FROM pg_database WHERE datname = current_database())
    GROUP BY w.relation
),
ranked AS
(
    SELECT
        n.nspname                                                              AS schema_name,
        c.relname                                                              AS relation_name,
        s.mode                                                                 AS lock_mode,
        s.pid                                                                  AS holding_pid,
        s.usename                                                              AS role,
        s.application_name                                                    AS application_name,
        s.state                                                                AS state,
        round(extract(epoch FROM (now() - s.xact_start))::numeric, 1)         AS xact_age_seconds,
        s.xact_start                                                          AS xact_start,
        COALESCE(w.waiters_blocked, 0)                                        AS waiters_blocked,
        left(regexp_replace(COALESCE(s.query, ''), '\s+', ' ', 'g'), 200)     AS query_text,
        row_number() OVER (ORDER BY (now() - s.xact_start) DESC, c.oid, s.pid) AS rnk
    FROM   strongest s
    JOIN   pg_class     c ON c.oid = s.relation
    JOIN   pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN waiters w ON w.relation = s.relation
    WHERE  s.mode_rn = 1
      AND  n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
)
SELECT
    r.rnk::int                                                                 AS rank,
    r.schema_name                                                              AS schema_name,
    r.relation_name                                                            AS relation_name,
    r.lock_mode                                                                AS lock_mode,
    r.holding_pid                                                              AS holding_pid,
    r.role                                                                     AS role,
    r.application_name                                                        AS application_name,
    r.state                                                                    AS state,
    r.xact_age_seconds                                                        AS xact_age_seconds,
    r.xact_start                                                               AS xact_start,
    r.waiters_blocked                                                          AS waiters_blocked,
    r.query_text                                                               AS query_text,
    CASE
        WHEN r.waiters_blocked > 0
            THEN 'Other sessions are currently waiting on a conflicting lock for this relation.'
        WHEN r.query_text = ''
            THEN 'query_text is blank: the holder is between statements, or its SQL text is not visible to this role.'
    END                                                                         AS notes
FROM   ranked r
WHERE  r.rnk <= 10

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No open transaction in this database currently holds a lock on a user relation.'
WHERE  NOT EXISTS (SELECT 1 FROM ranked)

ORDER BY rank;
