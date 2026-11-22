/*
    INSIGHT: Tables Ranked by Actual Bloat (pgstattuple_approx)

    What This Shows: The largest user tables in the current database (up to the
        50 biggest, by on-disk size), ranked by their actual dead-tuple
        percentage as measured by sampling the heap itself via
        pgstattuple_approx(), not by the cumulative pg_stat_user_tables
        counters. Up to 15 rows.

    How To Read It: dead_tuple_percent and approx_free_percent come straight
        from pgstattuple_approx(): dead_tuple_percent is reported as exact
        (every non-skipped page is read tuple by tuple; skipped pages are
        trusted, via the visibility map, to hold no dead tuples), while
        approx_free_percent and the underlying tuple counts are estimates.
        scanned_percent shows how much of the table was actually read - a low
        value (common on a large, mostly-vacuumed table) means the free-space
        and live-tuple figures lean more heavily on the free-space map and
        visibility map rather than a full scan, so treat them as directional:
        confirm a borderline case by running pgstattuple() on that one table.
        stat_n_dead_tup and last_autovacuum are the same table's live
        pg_stat_user_tables counters, included so you can see how far the
        cheap cumulative estimate has drifted from the physical reality -
        that counter can reset on crash recovery or stats-file loss and read
        low on a table that is still badly bloated. This insight is the
        authoritative, physical-scan companion to the Autovacuum Activity
        insight that ranks by n_dead_tup alone: use that one to watch trend
        cheaply across every table, and this one to confirm or rule out
        bloat on the tables it flags, or on any table scanned/sequential-scan
        reports feel slow for no planner-visible reason. Filtered to ordinary
        tables and materialized views in the current database only
        (current_database() - pg_stat_user_tables and pgstattuple_approx are
        both per-database); run separately per database to cover a multi-
        database cluster.

    Recommended Actions:
        1. For the top rows (highest dead_tuple_percent or approx_free_percent),
           run VACUUM (VERBOSE, ANALYZE) <table> off-peak and re-run this
           insight afterward to confirm the space was reclaimed.
        2. If dead_tuple_percent stays high immediately after a manual VACUUM,
           look for a long-running transaction or a lagging replication slot
           holding back the xmin horizon, or for VACUUM being starved by too
           few autovacuum workers or too aggressive cost-based throttling.
        3. If approx_free_percent is high but dead_tuple_percent is low, the
           table was bloated in the past and later vacuumed: the free space is
           reusable by new rows, but consider pg_repack/VACUUM FULL only if the
           table is not shrinking back down over time on its own.
        4. Where scanned_percent is low, treat the row as a flag to
           investigate, not a final verdict - confirm with pgstattuple() on
           that single table before committing to VACUUM FULL/pg_repack, since
           those require an exclusive lock or extra disk space.

    Requires Extension : pgstattuple
    Requirements : PostgreSQL 9.5+ (pgstattuple_approx). Caller needs EXECUTE on
        pgstattuple_approx (granted to superusers and the pg_stat_scan_tables
        role by default).
    Scope : Database-level
    Topic Area : Autovacuum Activity
    Row Limit : 15

    More info:
        https://www.postgresql.org/docs/current/pgstattuple.html
*/
WITH candidates AS
(
    SELECT
        c.oid,
        n.nspname AS schema_name,
        c.relname AS table_name,
        pg_relation_size(c.oid) AS table_size_bytes
    FROM   pg_class c
    JOIN   pg_namespace n ON n.oid = c.relnamespace
    WHERE  c.relkind IN ('r', 'm')
    AND    n.nspname NOT IN ('pg_catalog', 'information_schema')
    AND    n.nspname NOT LIKE 'pg\_toast%'
    AND    n.nspname NOT LIKE 'pg\_temp%'
    AND    pg_relation_size(c.oid) > 0
    ORDER BY pg_relation_size(c.oid) DESC
    LIMIT  50
),
approx AS
(
    SELECT
        cnd.oid,
        cnd.schema_name,
        cnd.table_name,
        cnd.table_size_bytes,
        pst.dead_tuple_percent,
        pst.approx_free_percent,
        pst.scanned_percent
    FROM   candidates cnd
    CROSS JOIN LATERAL pgstattuple_approx(cnd.oid) AS pst
),
ranked AS
(
    SELECT
        a.*,
        row_number() OVER (ORDER BY a.dead_tuple_percent DESC, a.approx_free_percent DESC, a.schema_name, a.table_name) AS rnk
    FROM   approx a
)
SELECT
    r.rnk::int                                       AS rank,
    r.schema_name                                    AS schema_name,
    r.table_name                                     AS table_name,
    pg_size_pretty(r.table_size_bytes)               AS table_size,
    round(r.dead_tuple_percent::numeric, 2)          AS dead_tuple_percent,
    round(r.approx_free_percent::numeric, 2)         AS approx_free_percent,
    round(r.scanned_percent::numeric, 1)             AS scanned_percent,
    st.n_dead_tup                                    AS stat_n_dead_tup,
    st.last_autovacuum                               AS last_autovacuum,
    CASE
        WHEN r.scanned_percent < 50
            THEN 'Only ' || round(r.scanned_percent::numeric, 1) || '% of the table was scanned (visibility-map skip-scan): dead_tuple_percent is exact, approx_free_percent/approx_tuple figures are estimates.'
    END                                               AS notes
FROM   ranked r
LEFT JOIN pg_stat_user_tables st ON st.relid = r.oid
WHERE  r.rnk <= 15

UNION ALL

SELECT NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
       'No user tables found in the current database (or none above 0 bytes) to evaluate for bloat.'
WHERE  NOT EXISTS (SELECT 1 FROM candidates)

ORDER BY rank;
