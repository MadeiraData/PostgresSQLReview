/*
    INSIGHT: Top Statements by I/O Time

    What This Shows: The ten statements (across all databases the role can see)
        that have spent the most cumulative time waiting on shared-buffer disk
        reads and writes since statistics were last reset, with each one's share
        of the cluster's total I/O time.

    How To Read It: total_io_ms is shared_blk_read_time plus shared_blk_write_time
        - the time PostgreSQL spent waiting on the storage layer while executing
        the statement, not CPU time. It requires track_io_timing = on; when it is
        off every row's total_io_ms is 0 and the notes column says so, since
        PostgreSQL does not collect the timing at all in that case (the values
        are not merely hidden, they are never measured). Read pct_of_total_io
        first to find the statements that dominate the cluster's disk-wait
        budget, then mean_io_ms_per_call to tell one slow statement (high mean,
        few calls) from a hot loop that is individually cheap but adds up (low
        mean, huge calls). shared_blks_read is the matching block count, so a
        high total_io_ms with a low shared_blks_read suggests slow storage
        rather than a missing index, and the reverse suggests the opposite.
        Counters are cumulative since pg_stat_statements_reset() or the last
        restart; a short accumulation window understates steady-state ranking.
        pg_stat_statements is cluster-wide but keyed by (queryid, dbid, userid),
        so the same query text run in two databases appears as two rows, each
        scoped to its own database - this insight does not filter to
        current_database().

    Recommended Actions:
        1. Enable track_io_timing if it is off; until then this insight cannot
           distinguish disk-bound statements from CPU-bound ones.
        2. Run EXPLAIN (ANALYZE, BUFFERS) on the top rows with realistic
           parameters to see which plan nodes generate the reads or writes.
        3. For a high mean_io_ms_per_call with few calls, look for a missing or
           unusable index, a sequential scan on a large table, or a plan that
           reads far more blocks than the query needs.
        4. For a low mean_io_ms_per_call with huge calls, check whether the
           working set fits shared_buffers and the OS cache, or whether the
           statement runs far more often than necessary (N+1 patterns).
        5. Compare against the Top Queries by Call Frequency insight to see
           whether a statement is here because of I/O cost per call or sheer
           volume.

    Requires Extension : pg_stat_statements
    Requirements : PostgreSQL 13+ (total_exec_time). track_io_timing = on for
        non-zero values; column names shared_blk_read_time/shared_blk_write_time
        apply from PostgreSQL 17 onward, blk_read_time/blk_write_time before
        that - both are read via to_jsonb so one file covers either.
    Scope : Cluster-level
    Topic Area : Top Queries
    Row Limit : 10

    More info:
        https://www.postgresql.org/docs/current/pgstatstatements.html
        https://www.postgresql.org/docs/current/runtime-config-statistics.html
*/
WITH stmts AS
(
    SELECT
        st.queryid,
        st.dbid,
        st.userid,
        st.calls,
        st.query,
        st.total_exec_time AS total_exec_ms,
        st.shared_blks_read,
        st.shared_blks_written,
        COALESCE((to_jsonb(st) ->> 'shared_blk_read_time')::float8,
                 (to_jsonb(st) ->> 'blk_read_time')::float8, 0)
        + COALESCE((to_jsonb(st) ->> 'shared_blk_write_time')::float8,
                   (to_jsonb(st) ->> 'blk_write_time')::float8, 0) AS total_io_ms
    FROM   pg_stat_statements st
    WHERE  st.query NOT ILIKE '%pg_stat_statements%'
    AND    st.query NOT ILIKE '%pg\_review\_%'  -- skip the review script own statements (check/insight DO blocks, pg_review_* temp tables)
),
ranked AS
(
    SELECT
        s.*,
        row_number() OVER (ORDER BY s.total_io_ms DESC, s.queryid, s.dbid, s.userid) AS rnk,
        sum(s.total_io_ms) OVER ()                                                   AS grand_total_io_ms
    FROM   stmts s
)
SELECT
    r.rnk::int                                                           AS rank,
    (SELECT d.datname FROM pg_database d WHERE d.oid = r.dbid)           AS database,
    pg_get_userbyid(r.userid)::text                                      AS role,
    r.queryid                                                            AS queryid,
    r.calls                                                              AS calls,
    round(r.total_io_ms::numeric, 2)                                     AS total_io_ms,
    round((100 * r.total_io_ms / NULLIF(r.grand_total_io_ms, 0))::numeric, 2) AS pct_of_total_io,
    round((r.total_io_ms / NULLIF(r.calls, 0))::numeric, 3)              AS mean_io_ms_per_call,
    r.shared_blks_read                                                   AS shared_blks_read,
    r.shared_blks_written                                                AS shared_blks_written,
    round(r.total_exec_ms::numeric, 2)                                   AS total_exec_ms,
    left(regexp_replace(r.query, '\s+', ' ', 'g'), 200)                  AS query_text,
    CASE
        WHEN COALESCE(current_setting('track_io_timing', true), 'off') = 'off'
            THEN 'track_io_timing is off: PostgreSQL does not measure block I/O time, so total_io_ms is 0 for every row and this ranking is not meaningful until it is enabled.'
    END                                                                   AS notes
FROM   ranked r
WHERE  r.rnk <= 10

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No statements recorded yet: run some workload, or statistics were just reset.'
WHERE  NOT EXISTS (SELECT 1 FROM stmts)

ORDER BY rank;
