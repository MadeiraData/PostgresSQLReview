/*
    INSIGHT: Top Statements by Average Rows Returned per Call

    What This Shows: The ten statements (across all databases the role can see)
        with the highest average row count per execution - rows returned for a
        SELECT, or rows affected for an INSERT/UPDATE/DELETE - since statistics
        were last reset, with each one's share of all rows produced by tracked
        statements.

    How To Read It: avg_rows_per_call = cumulative rows / cumulative calls.
        A high value with a low call count often means a single unbounded
        SELECT * or a bulk batch operation with no chunking; a high value with
        a high call count usually means a per-request query that is fetching
        far more rows than the application actually displays or uses (a classic
        missing-LIMIT / missing-pagination pattern, or a client discarding most
        of what it fetched). pct_of_total_rows is this statement's share of all
        rows returned by every tracked statement, so a row near the top with a
        small percentage is a one-off rather than a cluster-wide driver. Counters
        are cumulative since pg_stat_statements_reset() or the last restart, and
        this is not filtered to current_database() - the database column shows
        which database each statement ran against.

    Recommended Actions:
        1. For a high ratio with few calls, check whether the statement needs a
           LIMIT/cursor/pagination, or whether a bulk job should be chunked.
        2. For a high ratio with many calls, confirm the client actually consumes
           every returned row rather than fetching and discarding most of them.
        3. Cross-reference the same queryid against a time-based or I/O-based
           top-statements ranking to see whether the row volume is also costing
           execution time or disk I/O, not just network/memory.
        4. Consider narrowing the SELECT list, adding WHERE predicates, or moving
           large exports to server-side pagination or COPY.

    Requires Extension : pg_stat_statements
    Requirements : PostgreSQL 13+ (total_exec_time rename handled via a version-safe fallback); no special privileges beyond what pg_stat_statements itself requires.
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
        COALESCE((to_jsonb(st) ->> 'total_exec_time')::float8,
                 (to_jsonb(st) ->> 'total_time')::float8, 0) AS total_exec_ms
    FROM   pg_stat_statements st
    WHERE  st.calls > 0
    AND    st.query NOT ILIKE '%pg_stat_statements%'
    AND    st.query NOT ILIKE '%pg\_review\_%'  -- skip the review script own statements (check/insight DO blocks, pg_review_* temp tables)
),
ranked AS
(
    SELECT
        s.*,
        (s.rows::numeric / s.calls)                                   AS avg_rows_per_call,
        row_number() OVER (ORDER BY (s.rows::numeric / s.calls) DESC, s.queryid, s.dbid, s.userid) AS rnk,
        sum(s.rows) OVER ()                                           AS grand_total_rows
    FROM   stmts s
)
SELECT
    r.rnk::int                                                        AS rank,
    (SELECT d.datname FROM pg_database d WHERE d.oid = r.dbid)        AS database,
    pg_get_userbyid(r.userid)::text                                   AS role,
    r.queryid                                                         AS queryid,
    r.calls                                                           AS calls,
    r.rows                                                            AS total_rows_returned,
    round(r.avg_rows_per_call, 2)                                     AS avg_rows_per_call,
    round((100 * r.rows::numeric / NULLIF(r.grand_total_rows, 0))::numeric, 2) AS pct_of_total_rows,
    round(r.total_exec_ms::numeric, 2)                                AS total_exec_ms,
    left(regexp_replace(r.query, '\s+', ' ', 'g'), 200)               AS query_text,
    CASE
        WHEN r.calls < 5
            THEN 'Based on fewer than 5 calls: likely a one-off or bulk operation rather than a recurring query pattern.'
    END                                                                AS notes
FROM   ranked r
WHERE  r.rnk <= 10

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No statements with at least one call recorded yet: run some workload, or statistics were just reset.'
WHERE  NOT EXISTS (SELECT 1 FROM stmts)

ORDER BY rank;
