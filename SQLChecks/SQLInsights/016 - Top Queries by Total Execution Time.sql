/*
    INSIGHT: Top Queries by Total Execution Time

    What This Shows: The ten statements (across all databases the role can see)
        that have consumed the most cumulative wall-clock execution time since
        statistics were last reset, with each one's share of the cluster's total.
        This is the single most load-bearing pg_stat_statements ranking - it
        combines CPU time, lock wait and disk I/O wait into one number, which is
        what actually determines how much of the server's time a statement shape
        occupies.

    How To Read It: total_exec_ms is the sum of every execution's time for that
        normalized statement (by queryid); it does not separate CPU from I/O or
        lock wait - use the Top Statements by I/O Time insight alongside this one
        to see how much of a row's total_exec_ms is disk-wait. Read pct_of_total
        first to find which statements dominate the cluster's execution-time
        budget; a handful of rows usually account for most of it. Then compare
        mean_exec_ms against calls to tell one expensive statement (high mean,
        few calls) from a hot loop that is cheap per call but adds up from sheer
        volume (low mean, huge calls) - the two call for different fixes.
        rows_per_call is the average row count returned or affected per
        execution; a very low value with a high mean_exec_ms points at
        per-call overhead (planning, network round trips, triggers) rather than
        data volume. Counters are cumulative since pg_stat_statements_reset() or
        the last restart - a short accumulation window understates steady-state
        ranking, and the notes column does not restate this per row. PostgreSQL
        caps the number of distinct statements it tracks at
        pg_stat_statements.max (default 5000); once exceeded, the least-executed
        statements are evicted and this ranking still reflects only what remains
        tracked. pg_stat_statements is cluster-wide but keyed by
        (queryid, dbid, userid), so the same query text run in two databases
        appears as two rows, each scoped to its own database - this insight does
        not filter to current_database().

    Recommended Actions:
        1. Start with the top 1-2 rows by pct_of_total; fixing them moves the
           needle far more than anything further down the list.
        2. Run EXPLAIN (ANALYZE, BUFFERS) on each with realistic parameter
           values to see where the time actually goes.
        3. For a high mean_exec_ms with few calls, look for a missing or
           unusable index, a bad plan choice, or stale statistics.
        4. For a low mean_exec_ms with huge calls, look for N+1 patterns or
           batching opportunities - the fix is fewer round trips, not a faster
           plan.
        5. Cross-check against Top Statements by I/O Time: a row that ranks high
           here but low there is CPU- or lock-bound, not disk-bound.

    Requires Extension : pg_stat_statements
    Requirements : PostgreSQL 13+ (total_exec_time, mean_exec_time). Statement
        text is hidden for other roles' statements without pg_read_all_stats;
        the master/admin role on RDS has it.
    Scope : Cluster-level
    Topic Area : Top Queries
    Row Limit : 10

    More info:
        https://www.postgresql.org/docs/current/pgstatstatements.html
*/
WITH stmts AS
(
    SELECT
        st.queryid,
        st.dbid,
        st.userid,
        st.calls,
        st.rows,
        st.query,
        st.total_exec_time AS total_exec_ms,
        st.mean_exec_time  AS mean_exec_ms
    FROM   pg_stat_statements st
    WHERE  st.query NOT ILIKE '%pg_stat_statements%'
    AND    st.query NOT ILIKE '%pg\_review\_%'  -- skip the review script own statements (check/insight DO blocks, pg_review_* temp tables)
),
ranked AS
(
    SELECT
        s.*,
        row_number() OVER (ORDER BY s.total_exec_ms DESC, s.queryid, s.dbid, s.userid) AS rnk,
        sum(s.total_exec_ms) OVER ()                                                   AS grand_total_ms
    FROM   stmts s
)
SELECT
    r.rnk::int                                                              AS rank,
    (SELECT d.datname FROM pg_database d WHERE d.oid = r.dbid)              AS database,
    pg_get_userbyid(r.userid)::text                                         AS role,
    r.queryid                                                               AS queryid,
    r.calls                                                                 AS calls,
    round(r.total_exec_ms::numeric, 2)                                      AS total_exec_ms,
    round((100 * r.total_exec_ms / NULLIF(r.grand_total_ms, 0))::numeric, 2) AS pct_of_total,
    round(r.mean_exec_ms::numeric, 3)                                       AS mean_exec_ms,
    round((r.rows::numeric / NULLIF(r.calls, 0)), 2)                        AS rows_per_call,
    left(regexp_replace(r.query, '\s+', ' ', 'g'), 200)                     AS query_text,
    NULL::text                                                              AS notes
FROM   ranked r
WHERE  r.rnk <= 10

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No statements recorded yet: run some workload, or statistics were just reset.'
WHERE  NOT EXISTS (SELECT 1 FROM stmts)

ORDER BY rank;
