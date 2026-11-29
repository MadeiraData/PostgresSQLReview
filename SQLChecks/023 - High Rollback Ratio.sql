/* DESCRIPTION:
        1. Find the failing statements as errors in the server log and fix the application
           errors, deadlocks and timeouts behind them.
        2. Check whether the driver or connection pool sends a rollback after read-only work or
           when returning a connection; those are harmless but inflate the ratio.
        3. The counters are cumulative: compare two samples taken apart to see the current rate;
           the finding clears once the overall ratio falls below 10 percent or after a reset.

   What This Means: High rollback ratio detected in this database. A significant
   percentage of transactions are being rolled back instead of committed.

   WHY THIS MATTERS:
   A high rollback ratio can indicate application errors, failed transactions,
   deadlocks, lock timeouts, statement timeouts, constraint violations, retry
   behavior, or inefficient transaction handling. Beyond correctness concerns,
   frequent rollbacks waste work already performed and add unnecessary load.

   Business Impact: More than one in ten pieces of work is being cancelled instead of
       completed, which can mean failed customer actions and wasted server capacity; some
       of it may be harmless application behavior that only needs confirming.

   Recommendations:
   Review application logs and PostgreSQL logs for transaction errors.
   Investigate deadlocks, lock timeouts, statement timeouts, constraint
   violations, and application retry patterns. If the rollback volume is
   expected, document the reason and validate that it does not create
   unnecessary load.

   Scope : Database-level
   Category : Performance

   REFERENCES:
   https://www.postgresql.org/docs/current/monitoring-stats.html
   https://www.postgresql.org/docs/current/monitoring-stats.html#MONITORING-PG-STAT-DATABASE-VIEW
*/

/* ============================================================
   CHECK: High Rollback Ratio
   ============================================================ */

v_AdditionalInfo :=
(
    SELECT jsonb_build_object
    (
        'FindingReason',            'This database has a high rollback ratio.',
        'ThresholdRollbackPercent', 10,
        'MinimumTransactionCount',  1000,
        'DatabaseName',             datname,
        'Commits',                  xact_commit,
        'Rollbacks',                xact_rollback,
        'TotalTransactions',        xact_commit + xact_rollback,
        'RollbackPercent',
            ROUND(xact_rollback::numeric
                  / NULLIF(xact_commit + xact_rollback, 0) * 100, 2),
        'StatsReset',               stats_reset
    )
    FROM pg_stat_database
    WHERE datname = current_database()
      AND xact_commit + xact_rollback >= 1000
      AND xact_rollback::numeric
          / NULLIF(xact_commit + xact_rollback, 0) * 100 > 10
);

INSERT INTO pg_review_results
(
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
    'Transactions',
    'Database-level',
    CASE WHEN v_AdditionalInfo IS NULL THEN false ELSE true END,
    2,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 2 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 2 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 1 END,
    CASE
        WHEN v_AdditionalInfo IS NULL
            THEN 'Rollback ratio is within the expected range.'
        ELSE
            'Investigate application errors, failed transactions, deadlocks, timeouts, constraint violations, and retry behavior causing frequent rollbacks.'
    END,
    COALESCE(v_AdditionalInfo, '{}'::jsonb),
    'Production';