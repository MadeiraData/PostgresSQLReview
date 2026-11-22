/*
    INSIGHT: Tables Ranked by Dead Tuple Volume and Autovacuum Recency

    What This Shows: The tables in the current database carrying the most dead
        (unvacuumed) tuples right now, with each table's dead-tuple share of its
        own row count, its live row count and on-disk size, and how long it has
        been since autovacuum last completed on it. Up to 15 rows.

    How To Read It: n_dead_tup and n_live_tup are PostgreSQL's current-state
        counters for the table, reset to zero by VACUUM, not cumulative totals
        since stats_reset. dead_tuple_pct is n_dead_tup / (n_live_tup +
        n_dead_tup); a high percentage on a small table is often harmless churn,
        so weigh it together with table_size and the raw n_dead_tup count - a
        large absolute number of dead rows is what actually drives bloat and
        extra I/O. A NULL last_autovacuum with a non-trivial n_dead_tup means
        autovacuum has never completed on this table since it was created or
        last reset - check autovacuum_enabled and the table's scale-factor
        settings before assuming it is simply new. Under a long-running open
        transaction elsewhere in the database, n_dead_tup can understate the
        true number of dead rows, because PostgreSQL cannot yet report as dead
        any tuple that transaction could still see.

    Recommended Actions:
        1. Start with the rows holding the largest absolute n_dead_tup, not the
           highest dead_tuple_pct alone.
        2. If last_autovacuum is NULL or hours_since_last_autovacuum is large
           relative to the table's write rate, check autovacuum_enabled,
           autovacuum_vacuum_scale_factor and autovacuum_vacuum_cost_delay for
           that table and for the cluster defaults.
        3. If autovacuum_count is already high but dead tuples keep
           reaccumulating, the table's write rate is outrunning autovacuum -
           consider a lower per-table scale factor or more autovacuum workers.
        4. For a table that is both large and heavily bloated, run a manual
           VACUUM (VERBOSE) - or VACUUM (ANALYZE) if statistics look stale too -
           in a low-traffic window rather than waiting on the next autovacuum.

    Requires Extension : none
    Requirements : none. track_counts must be on (default) for these counters
        to accumulate.
    Scope : Database-level
    Topic Area : Autovacuum Activity
    Row Limit : 15

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html
        https://www.postgresql.org/docs/current/routine-vacuuming.html
*/
WITH deadrows AS
(
    SELECT
        s.relid,
        s.schemaname,
        s.relname,
        s.n_live_tup,
        s.n_dead_tup,
        s.last_autovacuum,
        s.autovacuum_count
    FROM   pg_stat_user_tables s
    WHERE  s.n_dead_tup > 0
    AND    s.schemaname NOT LIKE 'pg\_temp\_%'  -- skip temp tables, including the review script own pg_review_* scratch tables
),
ranked AS
(
    SELECT
        d.*,
        row_number() OVER (ORDER BY d.n_dead_tup DESC, d.relid)   AS rnk
    FROM   deadrows d
)
SELECT
    r.rnk::int                                                                              AS rank,
    r.schemaname::text                                                                     AS schema_name,
    r.relname::text                                                                        AS table_name,
    r.n_dead_tup                                                                            AS n_dead_tup,
    round((100.0 * r.n_dead_tup / NULLIF(r.n_live_tup + r.n_dead_tup, 0))::numeric, 2)       AS dead_tuple_pct,
    r.n_live_tup                                                                            AS n_live_tup,
    pg_size_pretty(pg_total_relation_size(r.relid))                                          AS table_size,
    r.last_autovacuum                                                                        AS last_autovacuum,
    round((EXTRACT(EPOCH FROM (clock_timestamp() - r.last_autovacuum)) / 3600.0)::numeric, 1) AS hours_since_last_autovacuum,
    r.autovacuum_count                                                                       AS autovacuum_count,
    CASE
        WHEN r.last_autovacuum IS NULL
            THEN 'Never autovacuumed since table creation or the last stats reset.'
    END                                                                                      AS notes
FROM   ranked r
WHERE  r.rnk <= 15

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No tables with dead tuples in this database right now: either nothing has been written since the last VACUUM, or statistics were just reset.'
WHERE  NOT EXISTS (SELECT 1 FROM deadrows)

ORDER BY rank;
