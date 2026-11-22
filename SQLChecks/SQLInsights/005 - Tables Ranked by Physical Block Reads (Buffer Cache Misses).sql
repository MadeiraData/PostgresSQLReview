/*
    INSIGHT: Tables Ranked by Physical Block Reads (Buffer Cache Misses)

    What This Shows: The tables in the current database that have caused the
        most blocks to be read from disk (not found in shared_buffers) since
        statistics were last reset, combining heap, index, and TOAST reads per
        table, with each table's share of the database's total reads and its
        own cache hit ratio. Up to 15 rows.

    How To Read It: blocks_read is PostgreSQL's own shared_buffers miss count,
        not a guarantee of physical disk I/O - the OS page cache can still
        serve the block, so this is a lower bound on real disk activity and an
        upper bound on shared_buffers pressure. cache_hit_pct is
        blocks_hit / (blocks_hit + blocks_read) for that table alone; a large,
        rarely-fully-cached table will always show a lower ratio than a small
        hot table, so read it together with table_size and
        pct_of_total_reads, not in isolation. pct_of_total_reads shows where
        shared_buffers churn is concentrated right now. Counters are
        cumulative since the last pg_stat_reset() or server restart, so a long
        uptime inflates both blocks_read and table_size-adjusted expectations -
        check stats_reset on pg_stat_database if the numbers look stale.

    Recommended Actions:
        1. Start with the rows holding the largest pct_of_total_reads - they
           are driving shared_buffers churn for the whole database.
        2. If a table's cache_hit_pct is low AND it is far smaller than
           shared_buffers, its access pattern (not its size) is evicting
           itself - look for a sequential-scan-heavy query plan or a missing
           index on it.
        3. If a table's cache_hit_pct is low but it is much larger than
           shared_buffers, that is expected; consider whether shared_buffers
           or effective_cache_size should grow, or whether the query pattern
           can be made more selective.
        4. Cross-check the query side with pg_stat_statements (top statements
           by execution time) to find which statements are driving the reads
           on these specific tables.

    Requires Extension : none
    Requirements : none. track_counts must be on (default) for these
        counters to accumulate.
    Scope : Database-level
    Topic Area : Cache and IO
    Row Limit : 15

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html
*/
WITH io AS
(
    SELECT
        s.relid,
        s.schemaname,
        s.relname,
        COALESCE(s.heap_blks_read, 0) + COALESCE(s.idx_blks_read, 0)
            + COALESCE(s.toast_blks_read, 0) + COALESCE(s.tidx_blks_read, 0)  AS blocks_read,
        COALESCE(s.heap_blks_hit, 0) + COALESCE(s.idx_blks_hit, 0)
            + COALESCE(s.toast_blks_hit, 0) + COALESCE(s.tidx_blks_hit, 0)    AS blocks_hit
    FROM   pg_statio_user_tables s
    WHERE  s.schemaname NOT LIKE 'pg\_temp\_%'  -- skip temp tables, including the review script own pg_review_* scratch tables
),
ranked AS
(
    SELECT
        i.*,
        row_number() OVER (ORDER BY i.blocks_read DESC, i.relid)             AS rnk,
        sum(i.blocks_read) OVER ()                                           AS grand_total_read
    FROM   io i
    WHERE  i.blocks_read > 0
)
SELECT
    r.rnk::int                                                               AS rank,
    r.schemaname::text                                                      AS schema_name,
    r.relname::text                                                         AS table_name,
    r.blocks_read                                                           AS blocks_read,
    pg_size_pretty(r.blocks_read * current_setting('block_size')::bigint)    AS blocks_read_size,
    r.blocks_hit                                                            AS blocks_hit,
    round((100.0 * r.blocks_hit / NULLIF(r.blocks_hit + r.blocks_read, 0))::numeric, 2) AS cache_hit_pct,
    round((100.0 * r.blocks_read / NULLIF(r.grand_total_read, 0))::numeric, 2)          AS pct_of_total_reads,
    pg_size_pretty(pg_total_relation_size(r.relid))                         AS table_size,
    CASE
        WHEN round((100.0 * r.blocks_hit / NULLIF(r.blocks_hit + r.blocks_read, 0))::numeric, 2) < 90
            THEN 'Cache hit ratio below 90% for this table; compare table_size to shared_buffers before concluding it is undersized.'
    END                                                                      AS notes
FROM   ranked r
WHERE  r.rnk <= 15

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No table reads recorded yet in this database: run some workload, or statistics were just reset.'
WHERE  NOT EXISTS (SELECT 1 FROM io WHERE io.blocks_read > 0)

ORDER BY rank;
