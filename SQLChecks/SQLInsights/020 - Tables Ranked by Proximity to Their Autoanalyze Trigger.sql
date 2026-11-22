/*
    INSIGHT: Tables Ranked by Proximity to Their Autoanalyze Trigger

    What This Shows: Every user table in the current database, ranked by how
        close its accumulated modifications (n_mod_since_analyze) are to the
        point that PostgreSQL's autovacuum launcher would trigger its next
        autoanalyze - expressed as a percentage of that table's own computed
        trigger threshold (autovacuum_analyze_threshold +
        autovacuum_analyze_scale_factor * live rows). Up to 20 rows.

    How To Read It: pct_of_analyze_trigger is modifications-so-far divided by
        the modification count PostgreSQL computes it needs before autoanalyze
        fires, times 100. 100% or above means the table has already
        accumulated enough changes to have triggered an autoanalyze; if
        last_analyze/last_autoanalyze is not recent despite that, autovacuum is
        falling behind on this table (busy autovacuum workers, a long-running
        autovacuum on another table, or autovacuum_enabled=false at the table
        level - flagged directly in autovacuum_enabled and notes). This
        insight computes the threshold from the cluster-wide GUCs only; a
        table with its own reloptions override of
        autovacuum_analyze_threshold or autovacuum_analyze_scale_factor is
        flagged in notes because its real trigger point differs from the one
        shown here. pct_of_analyze_trigger can run well above 100% after a
        single large bulk load or batch update, which is normal - look at
        last_analyze/last_autoanalyze alongside it to tell "about to be
        analyzed" from "autovacuum cannot keep up". n_mod_since_analyze is
        cumulative since the last ANALYZE (manual or auto), not since a
        pg_stat_reset(). pg_stat_user_tables is per-database, so this ranks
        only tables visible in current_database().

    Recommended Actions:
        1. For rows near or above 100% whose last_analyze/last_autoanalyze is
           stale, check for autovacuum_enabled=false, an autovacuum worker
           backlog (pg_stat_progress_analyze, pg_stat_activity), or a
           table-level threshold override that is set too high.
        2. Run ANALYZE manually on business-critical tables sitting well above
           100% if a query plan regression is suspected before autovacuum
           catches up.
        3. For tables that reach high pct_of_analyze_trigger every cycle from
           normal churn, consider a lower table-level
           autovacuum_analyze_scale_factor so statistics refresh sooner.
        4. Cross-check against EXPLAIN output on slow queries against these
           tables - stale statistics are a common cause of a sudden bad plan.

    Requires Extension : none
    Requirements : PostgreSQL 9.4+ (n_mod_since_analyze column). No special
        privilege beyond SELECT on the system catalogs/views, which every role
        has by default.
    Scope : Object-level
    Topic Area : Autovacuum Activity
    Row Limit : 20

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html
        https://www.postgresql.org/docs/current/routine-vacuuming.html#AUTOVACUUM
*/
WITH settings AS
(
    SELECT
        COALESCE(current_setting('autovacuum_analyze_threshold', true), '50')::bigint    AS analyze_threshold,
        COALESCE(current_setting('autovacuum_analyze_scale_factor', true), '0.1')::float8 AS analyze_scale_factor
),
tables AS
(
    SELECT
        st.schemaname                                                          AS schemaname,
        st.relname                                                             AS relname,
        st.n_live_tup                                                          AS n_live_tup,
        st.n_mod_since_analyze                                                 AS n_mod_since_analyze,
        st.last_analyze                                                        AS last_analyze,
        st.last_autoanalyze                                                    AS last_autoanalyze,
        NOT EXISTS
        (
            SELECT 1
            FROM   unnest(COALESCE(c.reloptions, ARRAY[]::text[])) opt
            WHERE  opt = 'autovacuum_enabled=false'
        )                                                                       AS autovacuum_enabled,
        EXISTS
        (
            SELECT 1
            FROM   unnest(COALESCE(c.reloptions, ARRAY[]::text[])) opt
            WHERE  opt LIKE 'autovacuum_analyze_threshold=%'
                OR opt LIKE 'autovacuum_analyze_scale_factor=%'
        )                                                                       AS has_threshold_override
    FROM   pg_stat_user_tables st
    JOIN   pg_class c ON c.oid = st.relid
    WHERE  st.schemaname NOT LIKE 'pg\_temp\_%'  -- skip temp tables, including the review script own pg_review_* scratch tables
),
calc AS
(
    SELECT
        t.*,
        (s.analyze_threshold + s.analyze_scale_factor * GREATEST(t.n_live_tup, 0))::numeric AS analyze_trigger_mods
    FROM   tables t
    CROSS JOIN settings s
),
ranked AS
(
    SELECT
        c.*,
        CASE WHEN c.analyze_trigger_mods > 0
            THEN round((100 * c.n_mod_since_analyze / c.analyze_trigger_mods)::numeric, 1)
            ELSE NULL
        END AS pct_of_analyze_trigger,
        row_number() OVER
        (
            ORDER BY
                CASE WHEN c.analyze_trigger_mods > 0
                    THEN (100 * c.n_mod_since_analyze / c.analyze_trigger_mods)
                    ELSE -1
                END DESC,
                c.schemaname,
                c.relname
        ) AS rnk
    FROM calc c
)
SELECT
    r.rnk::int                              AS rank,
    r.schemaname                            AS schema_name,
    r.relname                                AS table_name,
    r.n_live_tup                             AS live_rows,
    r.n_mod_since_analyze                    AS mod_since_analyze,
    round(r.analyze_trigger_mods, 0)::bigint AS analyze_trigger_mods,
    r.pct_of_analyze_trigger                 AS pct_of_analyze_trigger,
    r.autovacuum_enabled                     AS autovacuum_enabled,
    r.last_analyze                           AS last_analyze,
    r.last_autoanalyze                       AS last_autoanalyze,
    CASE
        WHEN NOT r.autovacuum_enabled
            THEN 'autovacuum_enabled=false at the table level: autoanalyze will never fire here regardless of pct_of_analyze_trigger.'
        WHEN r.has_threshold_override
            THEN 'Table has a per-table autovacuum_analyze_threshold/scale_factor override in reloptions: pct_of_analyze_trigger here uses the cluster-wide GUCs instead and may not match the table''s real trigger point.'
        WHEN r.analyze_trigger_mods = 0
            THEN 'Trigger threshold computed as 0 (autovacuum_analyze_threshold is 0 and the table has no live rows): any modification exceeds it.'
        WHEN r.last_analyze IS NULL AND r.last_autoanalyze IS NULL
            THEN 'Never analyzed since the table was created or statistics were last reset.'
    END                                       AS notes
FROM   ranked r
WHERE  r.rnk <= 20

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No user tables with statistics found in the current database.'
WHERE  NOT EXISTS (SELECT 1 FROM tables)

ORDER BY rank;
