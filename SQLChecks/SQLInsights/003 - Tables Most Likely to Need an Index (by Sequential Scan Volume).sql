/*
    INSIGHT: Tables Most Likely to Need an Index (by Sequential Scan Volume)

    What This Shows: The user tables in the current database that have had the
        most rows read via full sequential scans since statistics were last
        reset, ranked by total rows read (seq_tup_read), alongside how much
        index scans are used on the same table for comparison. Up to 20 rows.

    How To Read It: PostgreSQL has no missing-index advisor like SQL Server's
        missing-index DMVs; this is the standard heuristic DBAs use instead -
        a table being scanned sequentially and reading a large number of rows
        is a strong proxy for a predicate that has no useful index to support
        it. seq_tup_read is the cumulative row count read by sequential scans;
        avg_seq_tup_per_scan divides that by seq_scan to show whether each
        scan reads most of the table (classic missing-index signature) or
        just a few rows (often fine). index_usage_pct is index scans as a
        share of (index scans + sequential scans) on the same table - a low
        value means the planner rarely has an index to prefer. A top-ranked
        row with a high avg_seq_tup_per_scan and a low index_usage_pct is the
        strongest missing-index candidate; a small table (see live_rows) at
        the top is usually a false positive, since PostgreSQL's planner
        correctly prefers a sequential scan over an index scan on small
        tables. These counters are cumulative since the last pg_stat_reset()
        or server restart, so a recently reset or recently started instance
        may show little or no activity here yet.

    Recommended Actions:
        1. For top rows with high avg_seq_tup_per_scan and low
           index_usage_pct, identify the actual filter predicates hitting the
           table (pg_stat_statements, application logs, or auto_explain) and
           run EXPLAIN (ANALYZE, BUFFERS) against them.
        2. If a predicate column has no index, create one (CREATE INDEX
           CONCURRENTLY on a live table) and re-check this insight afterward
           to confirm seq_scan activity drops and idx_scan rises.
        3. Before adding an index, consider testing it cheaply with the
           hypopg extension to confirm the planner would actually use it.
        4. If last_analyze/last_autoanalyze is old, run ANALYZE first - stale
           statistics can also cause the planner to prefer a sequential scan
           over a perfectly good existing index.
        5. Treat small tables (low live_rows) at the top of this list as low
           priority: a sequential scan is often the fastest plan there.

    Requires Extension : none
    Requirements : none (pg_stat_user_tables columns used here are stable
        across all supported PostgreSQL versions). Needs the cluster-wide
        default track_counts = on (enabled by default) for the counters to be
        populated.
    Scope : Database-level
    Topic Area : Index Opportunities and Waste
    Row Limit : 20

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-USER-TABLES-VIEW
        https://www.postgresql.org/docs/current/planner-stats.html
*/
WITH tbl_stats AS
(
    SELECT
        s.relid,
        s.schemaname,
        s.relname,
        s.seq_scan,
        s.seq_tup_read,
        s.idx_scan,
        s.n_live_tup,
        s.last_analyze,
        s.last_autoanalyze
    FROM   pg_stat_user_tables s
    WHERE  s.seq_scan > 0
    AND    s.schemaname NOT LIKE 'pg\_temp\_%'  -- skip temp tables, including the review script own pg_review_* scratch tables
),
ranked AS
(
    SELECT
        t.*,
        round((t.seq_tup_read::numeric / NULLIF(t.seq_scan, 0)), 1)                                   AS avg_seq_tup_per_scan,
        round((100.0 * COALESCE(t.idx_scan, 0) / NULLIF(COALESCE(t.idx_scan, 0) + t.seq_scan, 0))::numeric, 1) AS index_usage_pct,
        pg_total_relation_size(t.relid)                                                                AS table_size_bytes,
        row_number() OVER (ORDER BY t.seq_tup_read DESC, t.relid)                                      AS rnk
    FROM   tbl_stats t
)
SELECT
    r.rnk::int                              AS rank,
    r.schemaname                            AS schema_name,
    r.relname                               AS table_name,
    r.seq_scan                              AS seq_scan,
    r.seq_tup_read                          AS seq_tup_read,
    r.avg_seq_tup_per_scan                  AS avg_seq_tup_per_scan,
    COALESCE(r.idx_scan, 0)                 AS idx_scan,
    r.index_usage_pct                       AS index_usage_pct,
    r.n_live_tup                            AS live_rows,
    pg_size_pretty(r.table_size_bytes)      AS table_size,
    CASE
        WHEN COALESCE(r.idx_scan, 0) = 0
            THEN 'No index scans recorded on this table: if a selective predicate is used here, it has no index to fall back on at all.'
        WHEN r.index_usage_pct < 50
            THEN 'Sequential scans outnumber index scans on this table: a supporting index may be missing or not selective enough for the planner to prefer it.'
        WHEN r.n_live_tup < 1000
            THEN 'Small table: a sequential scan is usually the planner''s correct choice here regardless of rank.'
        ELSE NULL
    END                                      AS notes
FROM   ranked r
WHERE  r.rnk <= 20

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No sequential scan activity recorded on any user table since the last statistics reset: run some workload, or statistics were just reset.'
WHERE  NOT EXISTS (SELECT 1 FROM tbl_stats)

ORDER BY rank;
