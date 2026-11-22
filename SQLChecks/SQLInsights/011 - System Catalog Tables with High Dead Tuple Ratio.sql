/*
    INSIGHT: System Catalog Tables with High Dead Tuple Ratio

    What This Shows: Up to 15 system catalog relations (pg_catalog and
        pg_toast, in the current database) ranked by the share of their rows
        that are dead, alongside the absolute dead-row count, live-row count,
        on-disk size, and when autovacuum last processed them. System catalogs
        (pg_class, pg_attribute, pg_depend, pg_type, pg_attrdef, ...) are
        ordinary heap tables under the hood and bloat exactly like user
        tables - the usual cause is heavy DDL churn: temporary tables created
        and dropped at a high rate, dynamic per-tenant schema creation, or
        migration tooling that runs many CREATE/DROP/ALTER statements. Because
        the planner consults these catalogs on every parse, a bloated
        pg_attribute or pg_class slows every query's planning time, not just
        one table's access.

    How To Read It: dead_tuple_pct is dead rows as a percentage of (live +
        dead); it is the more useful column here because catalog tables are
        usually tiny, so a handful of dead rows can dominate the percentage -
        watch for notes flagging that case and cross-check against the
        absolute dead_tuples column. A handful of system catalogs (pg_database,
        pg_authid, pg_tablespace, pg_shdepend, pg_shdescription,
        pg_db_role_setting, pg_auth_members, pg_subscription) are shared
        across the whole cluster in the pg_global tablespace, so their churn
        can come from activity in any database, not only the one this query
        is run against; everything else here is specific to the current
        database. Persistent high percentages alongside an old or absent
        last_autovacuum, especially on pg_attribute, pg_depend, pg_class or
        pg_type, point at DDL churn outrunning autovacuum's default thresholds
        (autovacuum_vacuum_scale_factor applies to catalogs the same as to
        user tables).

    Recommended Actions:
        1. For rows with a high dead_tuple_pct and a stale or null
           last_autovacuum, check whether autovacuum is keeping up overall
           (autovacuum_max_workers, autovacuum_naptime) and whether a
           long-running transaction is holding back cleanup
           (pg_stat_activity.xact_start).
        2. If the cause is application behavior (frequent CREATE/DROP TEMP
           TABLE, per-tenant schema provisioning, migration scripts run in a
           tight loop), reduce DDL frequency or reuse objects instead of
           recreating them.
        3. If a specific catalog is persistently bloated, VACUUM it directly
           (e.g. VACUUM pg_catalog.pg_attribute;) - this is safe and does not
           require an exclusive lock on user tables.
        4. Re-run after the next autovacuum cycle to confirm the ratio drops;
           if it does not, the DDL rate is likely outpacing autovacuum.

    Requires Extension : none
    Requirements : PostgreSQL 13+ (pg_stat_sys_tables). pg_read_all_stats or
        superuser-level visibility for full accuracy on a locked-down role.
    Scope : Database-level
    Topic Area : Autovacuum Activity
    Row Limit : 15

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html
        https://www.postgresql.org/docs/current/catalogs.html
*/
WITH sys AS
(
    SELECT
        t.relid,
        t.schemaname,
        t.relname,
        t.n_live_tup,
        t.n_dead_tup,
        t.last_autovacuum,
        t.autovacuum_count
    FROM   pg_stat_sys_tables t
),
ranked AS
(
    SELECT
        s.*,
        (s.n_live_tup + s.n_dead_tup)                                        AS total_tup,
        CASE WHEN (s.n_live_tup + s.n_dead_tup) > 0
             THEN 100.0 * s.n_dead_tup / (s.n_live_tup + s.n_dead_tup)
             ELSE 0
        END                                                                  AS dead_pct,
        row_number() OVER (
            ORDER BY
                CASE WHEN (s.n_live_tup + s.n_dead_tup) > 0
                     THEN 100.0 * s.n_dead_tup / (s.n_live_tup + s.n_dead_tup)
                     ELSE 0
                END DESC,
                s.n_dead_tup DESC,
                s.relid
        )                                                                    AS rnk
    FROM   sys s
)
SELECT
    r.rnk::int                                                               AS rank,
    r.schemaname                                                             AS schema_name,
    r.relname                                                                AS table_name,
    r.n_live_tup                                                             AS live_tuples,
    r.n_dead_tup                                                             AS dead_tuples,
    round(r.dead_pct::numeric, 2)                                            AS dead_tuple_pct,
    pg_size_pretty(pg_total_relation_size(r.relid))                          AS total_size,
    r.last_autovacuum,
    r.autovacuum_count,
    CASE
        WHEN r.n_live_tup = 0 AND r.n_dead_tup > 0
            THEN 'dead_tuple_pct is pinned at 100% because no live rows remain; use dead_tuples for magnitude.'
        WHEN r.total_tup < 20
            THEN 'Based on fewer than 20 total rows: the percentage is volatile, treat dead_tuples as the more reliable signal.'
        WHEN r.last_autovacuum IS NULL
            THEN 'No autovacuum recorded since the last stats reset or server start; dead tuples may simply be awaiting its next cycle.'
    END                                                                      AS notes
FROM   ranked r
WHERE  r.rnk <= 15

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No system catalog tables are tracked in pg_stat_sys_tables for this database (statistics may have just been reset).'
WHERE  NOT EXISTS (SELECT 1 FROM sys)

ORDER BY rank;
