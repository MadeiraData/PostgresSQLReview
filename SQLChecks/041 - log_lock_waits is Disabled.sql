
/* DESCRIPTION:
        1. Turn on log_lock_waits, so sessions that wait longer than deadlock_timeout
           (default 1 second) for a lock are logged; a reload is enough, no restart.
        2. On RDS or Aurora change it in the DB parameter group (Azure: server parameters,
           Cloud SQL: database flags).
        3. It is on by default from PostgreSQL 19; on very busy systems, watch log volume.

   What This Means: log_lock_waits is disabled. PostgreSQL is not configured to
   log sessions that wait longer than deadlock_timeout while trying to acquire
   a lock.

   WHY THIS MATTERS:
   Lock waits can cause application slowdowns, blocked sessions, transaction
   pileups, and operational incidents. Without lock-wait logging, it is harder
   to identify blocking patterns, problematic transactions, migration issues,
   and queries that hold locks for too long.

   Business Impact: When users are stuck waiting on each other's work, nothing is
       recorded, so the team struggles to find the cause of freezes and hangs and
       the same incidents may keep coming back.

   Recommendations:
   Enable log_lock_waits to improve visibility into lock contention. Review
   deadlock_timeout as well, because it controls how long PostgreSQL waits
   before logging lock waits when log_lock_waits is enabled.

   Scope : Cluster-level
   Category : Monitoring

   REFERENCES:
   https://www.postgresql.org/docs/current/runtime-config-logging.html
   https://www.postgresql.org/docs/current/runtime-config-locks.html
*/

v_AdditionalInfo := (
    SELECT CASE
        WHEN current_setting('log_lock_waits', true) = 'on'
            THEN NULL::jsonb
        ELSE jsonb_build_object(
            'LogLockWaits',
                current_setting('log_lock_waits', true),
            'DeadlockTimeout',
                current_setting('deadlock_timeout', true),
            'FindingReason',
                'log_lock_waits is disabled, so PostgreSQL is not logging long lock waits.'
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
            THEN 'log_lock_waits is enabled.'
        ELSE
            'Enable log_lock_waits to improve visibility into lock contention and long lock waits.'
    END,
    COALESCE(v_AdditionalInfo, '{}'::jsonb),
    'Production';