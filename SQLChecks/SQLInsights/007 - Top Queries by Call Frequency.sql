/*
    INSIGHT: Top 10 Queries by Call Frequency

    What This Shows: The ten statements (across all databases the role can see)
        that have been executed the most times since statistics were last reset,
        with each one's share of total calls and its per-call cost.

    How To Read It: calls is the cumulative execution count since
        pg_stat_statements_reset() or a restart; pct_of_total_calls is this
        statement's share of all calls recorded. A statement with very high
        calls and a low mean_exec_ms is the classic "chatty" or N+1 pattern -
        one logical operation fired once per row in a loop, usually from an
        ORM, instead of a single batched query. A statement with high calls
        AND a high mean_exec_ms is a hot path worth tuning directly, since its
        total cost compounds with every call. rows_per_call close to 1
        alongside very high calls is a strong N+1 signal; rows_per_call in the
        hundreds or thousands suggests a reporting or batch query instead.
        Counters are cumulative since pg_stat_statements_reset() or a restart,
        so a long uptime inflates calls even for statements that are
        individually rare per unit time.

    Recommended Actions:
        1. For top rows with low mean_exec_ms, check the application/ORM code
           path that issues them for a loop that could be replaced by a single
           batched query (IN (...), a JOIN, or array_agg/unnest).
        2. For rows with both high calls and high mean_exec_ms, tune the
           statement itself first (EXPLAIN (ANALYZE, BUFFERS), indexing) - it
           both runs often and is individually expensive.
        3. Compare rows_per_call against what the application actually needs;
           a value near 1 fetched in a loop is the strongest N+1 signal.
        4. Re-run after a code fix and confirm pct_of_total_calls dropped.

    Requires Extension : pg_stat_statements
    Requirements : PostgreSQL 13+ (total_exec_time/mean_exec_time column names).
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
        st.query,
        st.total_exec_time AS total_exec_ms,
        st.mean_exec_time  AS mean_exec_ms,
        st.rows            AS total_rows
    FROM   pg_stat_statements st
    WHERE  st.query NOT ILIKE '%pg_stat_statements%'
    AND    st.query NOT ILIKE '%pg\_review\_%'  -- skip the review script own statements (check/insight DO blocks, pg_review_* temp tables)
),
ranked AS
(
    SELECT
        s.*,
        row_number() OVER (ORDER BY s.calls DESC, s.queryid, s.dbid, s.userid) AS rnk,
        sum(s.calls) OVER ()                                                  AS grand_total_calls
    FROM   stmts s
)
SELECT
    r.rnk::int                                                        AS rank,
    (SELECT d.datname FROM pg_database d WHERE d.oid = r.dbid)        AS database,
    pg_get_userbyid(r.userid)::text                                   AS role,
    r.queryid                                                         AS queryid,
    r.calls                                                           AS calls,
    round((100 * r.calls::numeric / NULLIF(r.grand_total_calls, 0))::numeric, 2) AS pct_of_total_calls,
    round(r.mean_exec_ms::numeric, 3)                                 AS mean_exec_ms,
    round(r.total_exec_ms::numeric, 2)                                AS total_exec_ms,
    round((r.total_rows::numeric / NULLIF(r.calls, 0)), 2)            AS rows_per_call,
    left(regexp_replace(r.query, '\s+', ' ', 'g'), 200)               AS query_text,
    CASE
        WHEN r.calls > 1000 AND r.mean_exec_ms < 1
            THEN 'High call count with sub-millisecond mean time: check for an N+1 / per-row loop pattern that could be batched.'
    END                                                               AS notes
FROM   ranked r
WHERE  r.rnk <= 10

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No statements recorded yet: run some workload, or statistics were just reset.'
WHERE  NOT EXISTS (SELECT 1 FROM stmts)

ORDER BY rank;
