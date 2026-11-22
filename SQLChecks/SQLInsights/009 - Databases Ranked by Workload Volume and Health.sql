/*
    INSIGHT: Databases Ranked by Workload Volume and Health

    What This Shows: Every database in the cluster (pg_stat_database), ranked
        by total transaction volume, with the headline health ratios shown
        side by side: cache hit rate, rollback rate, temp-file spill,
        deadlocks and conflicts. This is the single page a DBA opens first
        when asked "what is this server actually doing right now" - and it
        is the drill-down behind the shipped High Rollback Ratio and High
        Cache Miss Ratio checks: it shows every database's actual figures,
        not only the one(s) that happen to cross a single pass/fail
        threshold.

    How To Read It: total_transactions is xact_commit + xact_rollback since
        stats_reset - the busiest databases sort first. rollback_pct is
        xact_rollback / total_transactions * 100 (the shipped check flags a
        database over 10% once total_transactions >= 1000; below that volume
        treat the ratio as noise). cache_hit_pct is blks_hit /
        (blks_hit + blks_read) * 100 - the shipped check flags a database
        under roughly 95% once block accesses reach 100,000; lower values
        mean more reads are coming from disk than from shared_buffers.
        temp_bytes / temp_files are cumulative disk-spill volume from sorts
        or hashes that did not fit in work_mem. deadlocks and conflicts are
        cumulative counts since stats_reset - any nonzero value deserves a
        look regardless of where the row ranks. hours_since_reset shows how
        long the cumulative counters have been accumulating: a database reset
        minutes ago can show a misleadingly small transaction count or an
        unrepresentative ratio, which is why notes flags rows with too little
        data to trust yet. stats_reset (and therefore hours_since_reset) is
        NULL when PostgreSQL has never recorded an explicit reset for that
        database - the counters are still accumulating since the database
        was created, which notes calls out.

    Recommended Actions:
        1. Start with the busiest databases (lowest rank numbers) - tuning
           effort there pays off first.
        2. For low cache_hit_pct, check shared_buffers sizing and look for
           missing indexes or large sequential scans via pg_stat_user_tables
           or pg_stat_statements.
        3. For high rollback_pct, review application and PostgreSQL logs for
           constraint violations, lock timeouts, statement timeouts, and
           retry storms.
        4. For nonzero temp_bytes, raise work_mem for the responsible
           queries, or find and fix the unindexed joins/sorts behind them
           with pg_stat_statements.
        5. For nonzero deadlocks, enable log_lock_waits and review lock
           acquisition order in the application.

    Requires Extension : none
    Requirements : PostgreSQL 9.2+ (conflicts, temp_files, temp_bytes,
        deadlocks were added in 9.2). pg_stat_database is visible to every
        role, no elevated privilege needed.
    Scope : Cluster/database-level
    Topic Area : Workload Overview
    Row Limit : 50

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-DATABASE-VIEW
*/
WITH dbs AS
(
    SELECT
        d.datname,
        d.numbackends,
        d.xact_commit,
        d.xact_rollback,
        d.blks_read,
        d.blks_hit,
        d.temp_files,
        d.temp_bytes,
        d.deadlocks,
        d.conflicts,
        d.stats_reset
    FROM   pg_stat_database d
    WHERE  d.datname IS NOT NULL
),
ranked AS
(
    SELECT
        b.*,
        (b.xact_commit + b.xact_rollback) AS total_transactions,
        row_number() OVER (ORDER BY (b.xact_commit + b.xact_rollback) DESC, b.datname) AS rnk
    FROM   dbs b
)
SELECT
    r.rnk::int                                                         AS rank,
    r.datname                                                          AS database,
    r.total_transactions                                               AS total_transactions,
    r.xact_commit                                                      AS commits,
    r.xact_rollback                                                    AS rollbacks,
    round((r.xact_rollback::numeric
           / NULLIF(r.total_transactions, 0) * 100), 2)                AS rollback_pct,
    round((r.blks_hit::numeric
           / NULLIF(r.blks_hit + r.blks_read, 0) * 100), 2)            AS cache_hit_pct,
    r.temp_bytes                                                       AS temp_bytes,
    r.temp_files                                                       AS temp_files,
    r.deadlocks                                                        AS deadlocks,
    r.conflicts                                                        AS conflicts,
    r.numbackends                                                      AS active_connections,
    round((EXTRACT(EPOCH FROM (clock_timestamp() - r.stats_reset))
           / 3600)::numeric, 1)                                        AS hours_since_reset,
    CASE
        WHEN r.total_transactions = 0
            THEN 'No transactions recorded since stats_reset: rollback_pct is not meaningful yet.'
        WHEN r.blks_hit + r.blks_read = 0
            THEN 'No block accesses recorded since stats_reset: cache_hit_pct is not meaningful yet.'
        WHEN r.stats_reset IS NULL
            THEN 'stats_reset is NULL: counters have accumulated since the database was created, not since an explicit reset.'
    END                                                                 AS notes
FROM   ranked r
WHERE  r.rnk <= 50

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No databases found in pg_stat_database: this should not happen on a reachable server.'
WHERE  NOT EXISTS (SELECT 1 FROM dbs)

ORDER BY rank;
