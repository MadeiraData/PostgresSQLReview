/*
    INSIGHT: Tables Ranked by Non-HOT Update Volume

    What This Shows: The tables in the current database generating the most
        non-HOT (non-Heap-Only-Tuple) update work, among all tables that have
        been updated at least once since statistics were last reset. For each
        table it shows how many of its updates could not use the HOT
        optimization, and what share of its total updates that represents.

    How To Read It: A HOT update rewrites a row in place on the same heap page
        without touching any index, provided the page has free space and no
        indexed column changed. A non-HOT update must insert a new entry into
        every index on the table, so non_hot_updates approximates the actual
        per-update index-maintenance work, WAL volume and bloat pressure the
        table is creating. Rows are ranked by the absolute count of non-HOT
        updates (non_hot_updates), not by the percentage alone, because a
        small, rarely-updated table with a high ratio matters less than a
        huge table generating millions of non-HOT writes. Use
        non_hot_update_pct to tell "structurally cannot be HOT" (ratio stays
        high regardless of volume - an indexed column is probably part of the
        UPDATE, or fillfactor leaves no free space) from "high volume,
        otherwise healthy" (ratio is low). n_tup_newpage_upd (NULL before
        PostgreSQL 14, flagged in notes) narrows this further to updates whose
        new row version landed on a different heap page entirely - the worst
        case for bloat and index maintenance. Counters are cumulative since
        the last pg_stat_reset() or server restart; table_size is a current
        snapshot, not cumulative.

    Recommended Actions:
        1. For top rows with a high non_hot_update_pct, check whether an
           indexed column is part of the UPDATE's SET list - that alone
           disables HOT for the row regardless of free page space.
        2. If no indexed column changes, consider lowering the table's
           fillfactor (e.g. 90 or 70) to leave page headroom for in-place
           updates, then let the next VACUUM (or a REINDEX/CLUSTER) take
           effect.
        3. Recheck this insight after a fillfactor change: non_hot_update_pct
           should fall once new tuples are written to pages with headroom.
        4. Rows high on non_hot_updates but low on non_hot_update_pct are
           simply high-write tables with healthy HOT behaviour - still worth
           reviewing for autovacuum cadence and index-count overhead, since
           every index on the table adds to non_hot_updates when HOT fails.

    Requires Extension : none
    Requirements : none beyond track_counts = on (the default). n_tup_newpage_upd
        is PostgreSQL 14+ and reads as NULL on older versions.
    Scope : Database-level
    Topic Area : Table Access Patterns
    Row Limit : 15

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html
        https://www.postgresql.org/docs/current/storage-hot.html
*/
WITH stats AS
(
    SELECT
        t.relid,
        t.schemaname,
        t.relname,
        t.n_tup_upd,
        t.n_tup_hot_upd,
        (to_jsonb(t) ->> 'n_tup_newpage_upd')::bigint AS n_tup_newpage_upd
    FROM   pg_stat_user_tables t
    WHERE  t.n_tup_upd > 0
    AND    t.schemaname NOT LIKE 'pg\_temp\_%'  -- skip temp tables, including the review script own pg_review_* scratch tables
),
ranked AS
(
    SELECT
        s.*,
        (s.n_tup_upd - s.n_tup_hot_upd)                                       AS non_hot_updates,
        row_number() OVER (ORDER BY (s.n_tup_upd - s.n_tup_hot_upd) DESC, s.relid) AS rnk
    FROM   stats s
)
SELECT
    r.rnk::int                                                             AS rank,
    r.schemaname::text                                                     AS schema_name,
    r.relname::text                                                        AS table_name,
    r.n_tup_upd                                                            AS n_tup_upd,
    r.n_tup_hot_upd                                                        AS n_tup_hot_upd,
    r.non_hot_updates                                                      AS non_hot_updates,
    round((100.0 * r.non_hot_updates / NULLIF(r.n_tup_upd, 0))::numeric, 2) AS non_hot_update_pct,
    r.n_tup_newpage_upd                                                    AS n_tup_newpage_upd,
    pg_size_pretty(pg_total_relation_size(r.relid))                        AS table_size,
    CASE
        WHEN r.n_tup_newpage_upd IS NULL
            THEN 'n_tup_newpage_upd is NULL: requires PostgreSQL 14 or later.'
    END                                                                     AS notes
FROM   ranked r
WHERE  r.rnk <= 15

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No tables with update activity found in the current database: run some UPDATE workload, or statistics were just reset.'
WHERE  NOT EXISTS (SELECT 1 FROM stats)

ORDER BY rank;
