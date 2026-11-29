
/* DESCRIPTION:
        1. Turn on track_io_timing, so query and database statistics show how long disk
           reads and writes take; a reload is enough, no restart.
        2. On RDS or Aurora change it in the DB parameter group (Azure: server parameters,
           Cloud SQL: database flags).
        3. On self-managed servers, run the pg_test_timing tool on the host first: on some
           platforms reading the clock is slow and the overhead can be significant.

   What This Means: track_io_timing is disabled. This prevents PostgreSQL from
   collecting block read and write timing information for query and database
   activity.

   WHY THIS MATTERS:
   Without I/O timing data, it is harder to distinguish CPU-bound workloads from
   I/O-bound workloads and to diagnose slow queries, storage latency, cache
   efficiency, and read/write bottlenecks.

   Business Impact: When the database slows down, the team cannot easily tell whether
       slow storage is the cause, so performance problems take longer to diagnose
       and may lead to costly guesses such as buying the wrong hardware.

   Recommendations:
   Consider enabling track_io_timing, especially for production systems where
   query performance troubleshooting is important. Test overhead in the target
   environment before enabling globally.

   Scope : Cluster-level
   Category : Monitoring

   REFERENCES:
   https://www.postgresql.org/docs/current/runtime-config-statistics.html
   https://www.postgresql.org/docs/current/monitoring-stats.html
*/

v_AdditionalInfo := (
    SELECT CASE
        WHEN current_setting('track_io_timing', true) = 'on'
            THEN NULL::jsonb
        ELSE jsonb_build_object(
            'TrackIOTiming',
                current_setting('track_io_timing', true),
            'FindingReason',
                'track_io_timing is disabled, so PostgreSQL is not collecting I/O timing statistics.'
        )
    END
);

INSERT INTO pg_review_results (
    CheckId,
    Title,
    Category,
    Scope,
    RequiresAttention,
    WorstCaseImpact,
    CurrentStateImpact,
    RecommendationEffort,
    RecommendationRisk,
    Recommendation,
    AdditionalInfo,
    ResponsibleDbaTeam
)
SELECT
    v_CheckId,
    v_CheckTitle,
    'Observability',
    'Cluster-level',
    CASE WHEN v_AdditionalInfo IS NULL THEN false ELSE true END,
    2,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 1 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 1 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 1 END,
    CASE
        WHEN v_AdditionalInfo IS NULL
            THEN 'track_io_timing is enabled.'
        ELSE
            'Consider enabling track_io_timing to improve visibility into PostgreSQL I/O latency and performance bottlenecks.'
    END,
    COALESCE(v_AdditionalInfo, '{}'::jsonb),
    'Production';