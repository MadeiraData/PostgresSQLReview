/*
    INSIGHT: Top Statements by Full-Page Image (FPI) Ratio

    What This Shows: The statements (across all databases the role can see,
        among those with at least 20 recorded WAL records since the counters
        began) whose Write-Ahead Log is proportionally dominated by full-page
        images, ranked by the percentage of their own WAL records that are FPIs.

    How To Read It: After a checkpoint, the first modification to any page
        (heap or index) writes a full-page image into WAL to protect against
        torn pages during crash recovery; every modification after that, until
        the next checkpoint, writes only the changed bytes. fpi_ratio_pct =
        100 * wal_fpi / wal_records for the statement. A high ratio sustained
        across a statement's whole lifetime (not just the few minutes right
        after a checkpoint, which is normal and expected) means that statement
        rarely gets to benefit from already-dirtied pages: either it touches a
        wide spread of pages each time it runs, or checkpoints are firing more
        often than its write pattern can amortize. This is a distinct signal
        from "Top Statements by WAL Generated" (pct_of_total_wal, an absolute
        byte-volume ranking over the same source): a bulk load can generate huge
        wal_mb with a low fpi_ratio_pct because most of its writes land on
        pages it already dirtied earlier in the same run, while a small,
        frequent UPDATE can show a high fpi_ratio_pct with modest wal_mb because
        each execution keeps landing on a page that was clean again by the time
        it ran. wal_mb is included so a high ratio can be weighed against how
        much WAL is actually at stake - a 100% ratio on a trickle of WAL matters
        far less than a 60% ratio on gigabytes of it. The minimum-20-records
        floor exists because a statement executed once or twice can show a
        trivial 100% ratio; it trades a little coverage for not letting rare
        statements dominate the top of the list. wal_fpi is a record count, not
        a byte share - the actual bytes an FPI costs on disk and over the wire
        depend on the wal_compression setting (off, pglz, lz4 or zstd), so the
        ratio itself is unaffected by whether compression is enabled. Counters
        are cumulative since pg_stat_statements_reset() or a server restart.

    Recommended Actions:
        1. For the top rows, check whether checkpoints are firing more often
           than checkpoint_timeout/max_wal_size would predict given the WAL
           volume (see Checkpoint Pressure Detected / High Requested Checkpoint
           Ratio) - frequent checkpoints turn ordinary small updates into
           FPI-heavy ones regardless of the statement.
        2. If wal_compression is off, consider turning it on (pglz, lz4 or
           zstd) to shrink full-page images on disk and over replication.
        3. For a statement with both a high ratio and a non-trivial wal_mb,
           check whether it touches a wide, scattered set of pages (which
           benefits less from checkpoint tuning alone) versus a narrow hot set
           that keeps getting caught by checkpoints.
        4. Cross-check the same queryid against "Top Statements by WAL
           Generated" to see whether its impact is proportional only (high
           ratio, modest bytes) or also large in absolute terms.

    Requires Extension : pg_stat_statements
    Requirements : PostgreSQL 13+ (wal_records, wal_fpi, wal_bytes). pg_read_all_stats
        (or superuser) to see query text and queryid for other roles' statements.
    Scope : Cluster-level
    Topic Area : Replication and WAL Load
    Row Limit : 10

    More info:
        https://www.postgresql.org/docs/current/pgstatstatements.html
        https://www.percona.com/blog/importance-of-tuning-checkpoint-in-postgresql/
        https://postgres.ai/docs/postgres-howtos/performance-optimization/monitoring/how-to-reduce-wal-generation-rates
*/
WITH stmts AS
(
    SELECT
        st.queryid,
        st.dbid,
        st.userid,
        st.calls,
        st.query,
        st.wal_records,
        st.wal_fpi,
        st.wal_bytes,
        round((100 * st.wal_fpi::numeric / NULLIF(st.wal_records, 0)), 2) AS fpi_ratio_pct
    FROM   pg_stat_statements st
    WHERE  st.query NOT ILIKE '%pg_stat_statements%'
    AND    st.query NOT ILIKE '%pg\_review\_%'  -- skip the review script own statements (check/insight DO blocks, pg_review_* temp tables)
    AND    COALESCE(st.wal_records, 0) >= 20
),
ranked AS
(
    SELECT
        s.*,
        row_number() OVER (ORDER BY s.fpi_ratio_pct DESC, s.wal_fpi DESC, s.queryid, s.dbid, s.userid) AS rnk
    FROM   stmts s
)
SELECT
    r.rnk::int                                           AS rank,
    (SELECT d.datname FROM pg_database d WHERE d.oid = r.dbid) AS database,
    pg_get_userbyid(r.userid)::text                      AS role,
    r.queryid                                            AS queryid,
    r.calls                                              AS calls,
    r.wal_records                                        AS wal_records,
    r.wal_fpi                                            AS wal_fpi,
    r.fpi_ratio_pct                                      AS fpi_ratio_pct,
    round((r.wal_bytes::numeric / 1048576.0), 2)         AS wal_mb,
    left(regexp_replace(r.query, '\s+', ' ', 'g'), 200)  AS query_text,
    CASE
        WHEN r.fpi_ratio_pct >= 90
            THEN 'fpi_ratio_pct >= 90%: nearly every WAL record from this statement is a full-page image; check checkpoint frequency (checkpoint_timeout, max_wal_size) before assuming the statement itself is at fault.'
    END                                                   AS notes
FROM   ranked r
WHERE  r.rnk <= 10

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No statements with at least 20 recorded WAL records yet: run a write workload, or statistics were just reset.'
WHERE  NOT EXISTS (SELECT 1 FROM stmts)

ORDER BY rank;
