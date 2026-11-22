/*
    INSIGHT: Top Statements by WAL Generated

    What This Shows: The ten statements (across all databases the role can see)
        that have generated the most Write-Ahead Log (WAL) bytes since each
        statement's own counters began (pg_stat_statements.stats_since), with
        each one's share of the total WAL seen across all tracked statements and
        an approximate steady-state generation rate.

    How To Read It: wal_bytes_total is the cumulative WAL bytes attributed to
        the statement by pg_stat_statements (available since PostgreSQL 13).
        pct_of_total_wal is this statement's share of WAL across every tracked
        statement, so a small number of rows at the top usually account for most
        write-ahead log traffic. wal_mb_per_sec divides wal_bytes_total by the
        seconds since stats_since, giving an approximate steady generation rate;
        treat it as an average over the counter's whole lifetime, not a live
        rate, and expect it to read high right after a reset because the
        denominator (elapsed time) is still small. wal_fpi is the count of
        full-page images included in wal_bytes_total; their actual compressed
        size depends on the wal_compression setting (off, pglz, lz4 or zstd), so
        it is reported as a raw count rather than an estimated byte share, which
        would be unreliable. A non-zero wal_fpi shortly after a checkpoint is
        normal and the notes column flags it; it does not by itself mean the
        statement is inefficient. Focus first on rows with a high pct_of_total_wal: these are
        the statements that would benefit most from smaller transactions, batched
        writes, fewer or narrower indexes to maintain, or reduced full_page_writes
        pressure (via checkpoint tuning, not by disabling full_page_writes, which
        protects against torn pages). Counters are cumulative since each
        statement's stats_since (a per-query reset timestamp) or a server
        restart; pg_stat_statements_reset() restarts it for all rows at once.

    Recommended Actions:
        1. For the top rows, inspect the statement text for bulk INSERT/UPDATE/
           DELETE, unlogged-eligible workloads, or UPDATEs touching many indexed
           columns (each index change adds its own WAL).
        2. Compare wal_bytes_total to calls: a high mean_wal_bytes_per_call
           suggests large individual transactions or wide rows; a low mean with
           huge calls suggests a frequent but currently acceptable pattern worth
           watching as volume grows.
        3. If wal_fpi stays non-zero for a statement well outside the first few
           minutes after a checkpoint, review checkpoint_timeout, max_wal_size
           and checkpoint_completion_target (see Checkpoint Pressure Detected).
        4. Cross-check with replication and archiving health (Replication Lag
           Detected, WAL Archiving Failures) - the statements here are usually
           the source of load those checks are reacting to.

    Requires Extension : pg_stat_statements
    Requirements : PostgreSQL 13+ (wal_bytes, wal_fpi). PostgreSQL 14+ for the
        per-statement stats_since column used for wal_mb_per_sec; on an older
        server this column is absent and the insight will fail to plan, so it
        requires 14+ outright. pg_read_all_stats (or superuser) to see query
        text and queryid for other roles' statements.
    Scope : Cluster-level
    Topic Area : Replication and WAL Load
    Row Limit : 10

    More info:
        https://www.postgresql.org/docs/current/pgstatstatements.html
        https://v2.postgres.ai/docs/postgres-howtos/performance-optimization/monitoring/how-to-reduce-wal-generation-rates
*/
WITH stmts AS
(
    SELECT
        st.queryid,
        st.dbid,
        st.userid,
        st.calls,
        st.query,
        st.wal_bytes,
        st.wal_fpi,
        st.wal_records,
        st.stats_since
    FROM   pg_stat_statements st
    WHERE  st.query NOT ILIKE '%pg_stat_statements%'
    AND    st.query NOT ILIKE '%pg\_review\_%'  -- skip the review script own statements (check/insight DO blocks, pg_review_* temp tables)
    AND    COALESCE(st.wal_bytes, 0) > 0
),
ranked AS
(
    SELECT
        s.*,
        row_number() OVER (ORDER BY s.wal_bytes DESC, s.queryid, s.dbid, s.userid) AS rnk,
        sum(s.wal_bytes) OVER ()                                                  AS grand_total_wal
    FROM   stmts s
)
SELECT
    r.rnk::int                                                           AS rank,
    (SELECT d.datname FROM pg_database d WHERE d.oid = r.dbid)           AS database,
    pg_get_userbyid(r.userid)::text                                      AS role,
    r.queryid                                                            AS queryid,
    r.calls                                                              AS calls,
    r.wal_bytes::numeric                                                 AS wal_bytes_total,
    round((100 * r.wal_bytes / NULLIF(r.grand_total_wal, 0))::numeric, 2) AS pct_of_total_wal,
    round((r.wal_bytes / NULLIF(r.calls, 0))::numeric, 2)                AS mean_wal_bytes_per_call,
    round((r.wal_bytes::numeric / 1048576.0
        / NULLIF(extract(epoch FROM (now() - r.stats_since)), 0))::numeric, 4)
                                                                          AS wal_mb_per_sec,
    r.wal_fpi                                                            AS wal_fpi,
    left(regexp_replace(r.query, '\s+', ' ', 'g'), 200)                  AS query_text,
    CASE
        WHEN r.stats_since > now() - interval '10 minutes'
            THEN 'stats_since is recent (counters reset or statement newly seen): wal_mb_per_sec is based on a short window and may be unstable.'
        WHEN r.wal_fpi > 0
            THEN 'wal_fpi > 0: this statement''s WAL includes full-page images, expected shortly after a checkpoint and not necessarily a problem.'
    END                                                                  AS notes
FROM   ranked r
WHERE  r.rnk <= 10

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No statements with WAL activity recorded yet: run a write workload, or statistics were just reset.'
WHERE  NOT EXISTS (SELECT 1 FROM stmts)

ORDER BY rank;
