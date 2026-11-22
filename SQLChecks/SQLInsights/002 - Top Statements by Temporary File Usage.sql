/*
    INSIGHT: Top Statements by Temporary File Usage

    What This Shows: The ten statements (across every database the connecting
        role can see) that have written the most temporary file data since
        statistics were last reset - the per-query detail behind a database's
        pg_stat_database.temp_bytes total. PostgreSQL spills a sort, hash join,
        or hash aggregate to a temporary file on disk when it cannot complete
        within work_mem, so a high rank here names the exact query responsible
        for that spill volume.

    How To Read It: temp_bytes_written (temp_blks_written * 8kB) is the ranking
        metric and uses the same unit as pg_stat_database.temp_bytes, so this
        is literally that cluster-wide counter broken down by statement. The
        result is not filtered to current_database(): the database column
        identifies which one each row belongs to. temp_bytes_read is shown for
        context only (it does not affect rank) - a statement that reads back
        its own spilled data, such as a merge join consuming an earlier sort's
        temp file, pays for both the write and the read. temp_io_time_ms is
        the time spent on that temporary-block I/O; it is only populated on
        PostgreSQL 17+ with track_io_timing on, and reads as zero otherwise
        (the notes column says why). Counters are cumulative since
        pg_stat_statements_reset() or a restart, so a high total can reflect
        long uptime rather than a current spike. Start with the highest
        pct_of_total_temp_written row, then check
        mean_temp_bytes_written_per_call: a high mean with few calls is one
        oversized one-off query; a low mean with a huge call count is a
        frequent query that would benefit from a small work_mem increase or a
        supporting index that lets it avoid the sort/hash entirely.

    Recommended Actions:
        1. Run EXPLAIN (ANALYZE, BUFFERS) on the top rows and look for
           "Sort Method: external merge" or a hash join/aggregate reporting
           disk usage - that confirms the spill and shows its size.
        2. Add or fix an index that lets the planner avoid the sort, or
           rewrite the query to reduce the row set before it sorts or hashes.
        3. For a genuinely large one-off operation, raise work_mem for that
           session or query rather than cluster-wide: work_mem is allocated
           per sort/hash node per backend, so a blanket increase multiplies
           fast under concurrency.
        4. Enable track_io_timing if it is off, so temp_io_time_ms reflects
           real I/O wait instead of reading as zero.

    Requires Extension : pg_stat_statements
    Requirements : PostgreSQL 13+ (total_exec_time). temp_blk_read_time and
        temp_blk_write_time need PostgreSQL 17+ with track_io_timing = on for
        full fidelity.
    Scope : Cluster-level
    Topic Area : Temp Files and Memory
    Row Limit : 10

    More info:
        https://www.postgresql.org/docs/current/pgstatstatements.html
        https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-DATABASE-VIEW
*/
WITH stmts AS
(
    SELECT
        st.queryid,
        st.dbid,
        st.userid,
        st.calls,
        st.query,
        st.temp_blks_written                                          AS temp_blks_written,
        st.temp_blks_read                                             AS temp_blks_read,
        COALESCE((to_jsonb(st) ->> 'temp_blk_write_time')::float8, 0)
        + COALESCE((to_jsonb(st) ->> 'temp_blk_read_time')::float8, 0) AS temp_io_ms
    FROM   pg_stat_statements st
    WHERE  st.query NOT ILIKE '%pg_stat_statements%'
    AND    st.query NOT ILIKE '%pg\_review\_%'  -- skip the review script own statements (check/insight DO blocks, pg_review_* temp tables)
    AND    (st.temp_blks_written > 0 OR st.temp_blks_read > 0)
),
ranked AS
(
    SELECT
        s.*,
        row_number() OVER (ORDER BY s.temp_blks_written DESC, s.temp_blks_read DESC, s.queryid, s.dbid, s.userid) AS rnk,
        sum(s.temp_blks_written) OVER ()                              AS grand_total_blks_written
    FROM   stmts s
)
SELECT
    r.rnk::int                                                        AS rank,
    (SELECT d.datname FROM pg_database d WHERE d.oid = r.dbid)        AS database,
    pg_get_userbyid(r.userid)::text                                   AS role,
    r.queryid                                                         AS queryid,
    r.calls                                                           AS calls,
    (r.temp_blks_written * 8192)::bigint                              AS temp_bytes_written,
    round((100.0 * r.temp_blks_written) / NULLIF(r.grand_total_blks_written, 0), 2) AS pct_of_total_temp_written,
    round((r.temp_blks_written * 8192)::numeric / NULLIF(r.calls, 0), 0) AS mean_temp_bytes_written_per_call,
    (r.temp_blks_read * 8192)::bigint                                 AS temp_bytes_read,
    round(r.temp_io_ms::numeric, 2)                                   AS temp_io_time_ms,
    left(regexp_replace(r.query, '\s+', ' ', 'g'), 200)               AS query_text,
    CASE
        WHEN COALESCE(current_setting('track_io_timing', true), 'off') = 'off'
            THEN 'track_io_timing is off: temp_io_time_ms is not measured (shown as 0).'
        WHEN COALESCE(current_setting('server_version_num', true)::int, 0) < 170000
            THEN 'PostgreSQL version is older than 17: temp_blk_read_time/temp_blk_write_time do not exist, temp_io_time_ms shown as 0.'
    END                                                                AS notes
FROM   ranked r
WHERE  r.rnk <= 10

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No statements have written or read temporary files since statistics were last reset: no sort/hash spills detected, or statistics were just reset.'
WHERE  NOT EXISTS (SELECT 1 FROM stmts)

ORDER BY rank;
