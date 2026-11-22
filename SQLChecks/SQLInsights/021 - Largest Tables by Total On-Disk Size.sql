/*
    INSIGHT: Largest Tables by Total On-Disk Size

    What This Shows: The 20 ordinary user tables in the current database that
        consume the most on-disk space, broken down into table (heap + TOAST)
        bytes and index bytes, each table's share of the whole database's size,
        and its current live-row estimate.

    How To Read It: total_size is pg_total_relation_size() (table + TOAST + free
        space map + visibility map, plus every index on the table). table_size is
        the same minus indexes. Sizes are an instantaneous on-disk snapshot - they
        include any free space left behind by deletes/updates that VACUUM has not
        yet reclaimed, so a table can look larger than its live row count would
        suggest; that is a bloat signal, not a measurement error. pct_of_database
        shows how concentrated the database's storage is - a handful of tables
        responsible for most of pg_database_size usually deserve the first look
        before any capacity, archiving, or storage-upgrade decision. A partitioned
        table's parent holds no storage of its own, so each partition appears here
        as its own row rather than rolled up under the parent. live_rows is the
        planner's row-count estimate (pg_stat_user_tables.n_live_tup, refreshed by
        autovacuum/ANALYZE), not an exact COUNT(*).

    Recommended Actions:
        1. Start with the top few rows when planning a disk-space upgrade, an
           archiving project, or investigating an unexplained volume increase.
        2. Compare table_size to index_size - a table whose indexes are much
           larger than its own data may be carrying more indexes than it needs;
           check per-index usage (the Index Opportunities and Waste insights)
           before dropping anything.
        3. If table_size looks large relative to live_rows, check dead-tuple
           ratio and last vacuum/autovacuum activity (the Autovacuum Activity
           insights) before assuming this is legitimate data growth.
        4. For partitioned tables, use the per-partition rows to decide which
           old partitions are candidates for archiving or detaching.

    Requires Extension : none
    Requirements : none
    Scope : Database-level
    Topic Area : Table Access Patterns
    Row Limit : 20

    More info:
        https://www.postgresql.org/docs/current/functions-admin.html#FUNCTIONS-ADMIN-DBSIZE
*/
WITH db_size AS
(
    SELECT pg_database_size(current_database()) AS total_db_bytes
),
tbl AS
(
    SELECT
        c.oid                                                             AS reloid,
        n.nspname                                                         AS schema_name,
        c.relname                                                         AS table_name,
        pg_table_size(c.oid)                                              AS table_bytes,
        pg_indexes_size(c.oid)                                            AS index_bytes,
        pg_total_relation_size(c.oid)                                     AS total_bytes,
        COALESCE(s.n_live_tup, 0)                                         AS live_rows
    FROM   pg_class c
    JOIN   pg_namespace n ON n.oid = c.relnamespace
    LEFT JOIN pg_stat_user_tables s ON s.relid = c.oid
    WHERE  c.relkind = 'r'
    AND    n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
    AND    n.nspname NOT LIKE 'pg\_temp\_%'
    AND    n.nspname NOT LIKE 'pg\_toast\_temp\_%'
),
ranked AS
(
    SELECT
        t.*,
        row_number() OVER (ORDER BY t.total_bytes DESC, t.schema_name, t.table_name) AS rnk
    FROM   tbl t
)
SELECT
    r.rnk::int                                                             AS rank,
    r.schema_name                                                          AS schema_name,
    r.table_name                                                           AS table_name,
    pg_size_pretty(r.total_bytes)                                          AS total_size,
    pg_size_pretty(r.table_bytes)                                          AS table_size,
    pg_size_pretty(r.index_bytes)                                          AS index_size,
    round((100 * r.total_bytes / NULLIF((SELECT total_db_bytes FROM db_size), 0))::numeric, 2) AS pct_of_database,
    r.live_rows                                                            AS live_rows,
    CASE
        WHEN r.table_bytes = 0
            THEN 'Table reports zero heap/TOAST size; likely just created, TRUNCATEd, or never written to.'
    END                                                                    AS notes
FROM   ranked r
WHERE  r.rnk <= 20

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No user tables found in the current database (' || current_database() || ').'
WHERE  NOT EXISTS (SELECT 1 FROM tbl)

ORDER BY rank;
