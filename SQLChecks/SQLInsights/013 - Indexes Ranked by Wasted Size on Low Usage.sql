/*
    INSIGHT: Indexes Ranked by Wasted Size on Low Usage

    What This Shows: Every index in the current database, ranked by a
        size-per-scan waste score (index size divided by scans recorded since
        the last statistics reset), highest first. This is the full-spectrum
        drill-down behind the shipped check "Large Indexes with Zero Scans",
        which only flags indexes over 100 MB with exactly zero scans: this
        insight also surfaces large indexes with just a handful of scans, and
        shows every index's real numbers instead of only the ones past that
        one threshold.

    How To Read It: waste_score_bytes_per_scan = index_size_bytes / (idx_scan + 1),
        so a never-scanned index's score equals its size in bytes, and a large
        index with only a few scans still rises toward the top even though its
        idx_scan is not exactly zero. idx_scan is cumulative since
        stats_reset_days_ago; a high score built on only a few hours or days of
        data is not evidence of anything, only a full business cycle (including
        month-end/quarter-end jobs and reporting) is. is_primary_key, is_unique
        and is_exclusion_constraint mark indexes that enforce a constraint -
        these cannot simply be dropped regardless of score; the notes column
        says so. Focus first on non-constraint indexes with a high score.
        pg_stat_user_indexes is scoped to the currently connected database
        (current_database()), so run this once per database to see the whole
        cluster. stats_reset_days_ago can be NULL - some managed platforms
        (observed on RDS) report no stats_reset timestamp for a database even
        though its counters are actively accumulating; when NULL, the notes
        column says the accumulation period is unknown rather than silently
        showing a blank.

    Recommended Actions:
        1. For non-constraint indexes at the top of the list, confirm idx_scan
           has stayed at or near zero across a full business cycle, not just
           since a recent restart or statistics reset.
        2. Check whether the index backs a rarely-run report, a batch or
           maintenance job, or a UNIQUE/EXCLUSION constraint before dropping it.
        3. Drop confirmed-unused indexes with DROP INDEX CONCURRENTLY to reclaim
           disk space and remove write overhead from INSERT/UPDATE/DELETE and
           VACUUM/autovacuum.
        4. For constraint-backed indexes with a high score, there is no dropping
           action available - treat the score as awareness of real write cost
           that must be tolerated for the constraint.

    Requires Extension : none
    Requirements : none
    Scope : Database-level
    Topic Area : Index Opportunities and Waste
    Row Limit : 15

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-ALL-INDEXES-VIEW
        https://www.postgresql.org/docs/current/indexes.html
*/
WITH idx AS
(
    SELECT
        s.schemaname                    AS schema_name,
        s.relname                       AS table_name,
        s.indexrelname                  AS index_name,
        s.idx_scan                      AS idx_scan,
        pg_relation_size(s.indexrelid)  AS index_size_bytes,
        i.indisunique                   AS is_unique,
        i.indisprimary                  AS is_primary_key,
        i.indisexclusion                AS is_exclusion_constraint
    FROM   pg_stat_user_indexes s
    JOIN   pg_index i
           ON i.indexrelid = s.indexrelid
    WHERE  s.schemaname NOT LIKE 'pg\_temp\_%'  -- skip temp tables, including the review script own pg_review_* scratch tables
),
db AS
(
    SELECT stats_reset FROM pg_stat_database WHERE datname = current_database()
),
ranked AS
(
    SELECT
        idx.*,
        (idx.index_size_bytes::numeric / (idx.idx_scan + 1)) AS waste_score_bytes_per_scan,
        row_number() OVER (
            ORDER BY (idx.index_size_bytes::numeric / (idx.idx_scan + 1)) DESC,
                     idx.index_size_bytes DESC,
                     idx.schema_name, idx.table_name, idx.index_name
        ) AS rnk
    FROM idx
)
SELECT
    r.rnk::int                                                  AS rank,
    r.schema_name                                               AS schema_name,
    r.table_name                                                AS table_name,
    r.index_name                                                AS index_name,
    r.idx_scan                                                  AS idx_scan,
    pg_size_pretty(r.index_size_bytes)                          AS index_size,
    r.index_size_bytes                                          AS index_size_bytes,
    round(r.waste_score_bytes_per_scan, 0)                      AS waste_score_bytes_per_scan,
    r.is_unique                                                 AS is_unique,
    r.is_primary_key                                            AS is_primary_key,
    r.is_exclusion_constraint                                   AS is_exclusion_constraint,
    EXTRACT(DAY FROM (now() - db.stats_reset))::int             AS stats_reset_days_ago,
    NULLIF(
        array_to_string(
            ARRAY[
                CASE
                    WHEN r.is_primary_key OR r.is_unique OR r.is_exclusion_constraint
                        THEN 'Enforces a constraint - cannot be dropped regardless of score without first removing the constraint.'
                    WHEN r.idx_scan = 0
                        THEN 'Zero scans recorded since the statistics reset - validate over a full business cycle before dropping.'
                END,
                CASE
                    WHEN db.stats_reset IS NULL
                        THEN 'Statistics reset time is unavailable on this instance, so the scan-count accumulation period is unknown.'
                END
            ],
            ' '
        ),
        ''
    )                                                            AS notes
FROM   ranked r
CROSS JOIN db
WHERE  r.rnk <= 15

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No user indexes found in the current database.'
WHERE  NOT EXISTS (SELECT 1 FROM idx)

ORDER BY rank;
