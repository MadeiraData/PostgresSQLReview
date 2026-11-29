
/* DESCRIPTION:
        1. Set log_min_duration_statement to about 1 second, so statements slower than that
           are logged for tuning; a reload is enough, no restart.
        2. On RDS or Aurora change it in the DB parameter group (Azure: server parameters,
           Cloud SQL: database flags).
        3. Watch log volume for a day and raise the threshold if it is too noisy; logged
           statements can contain data values, so restrict access to the logs.

   What This Means: slow statement logging is disabled. PostgreSQL is not
   configured to log long-running statements.

   WHY THIS MATTERS:
   Slow query logging is one of the most effective methods for identifying
   inefficient SQL statements, missing indexes, plan regressions, application
   bottlenecks, and workload changes. Without it, performance troubleshooting
   often requires reactive investigation after issues occur.

   Business Impact: When the application slows down, the team has no record of which
       requests were slow, so incidents take longer to diagnose and customers are
       affected for longer.

   Recommendations:
   Configure log_min_duration_statement to an appropriate threshold for the
   workload. Common starting values range from 500 ms to several seconds,
   depending on application requirements and logging volume considerations.
   
   Scope : Cluster-level
   Category : Performance

   REFERENCES:
   https://www.postgresql.org/docs/current/runtime-config-logging.html
*/

v_AdditionalInfo := (
    SELECT CASE
        WHEN current_setting('log_min_duration_statement', true)::integer >= 0
            THEN NULL::jsonb
        ELSE jsonb_build_object(
            'LogMinDurationStatement',
                current_setting('log_min_duration_statement', true),
            'FindingReason',
                'log_min_duration_statement is disabled (-1), so slow statements are not being logged.'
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
            THEN 'Slow statement logging is configured.'
        ELSE
            'Consider configuring log_min_duration_statement to capture long-running queries and improve performance troubleshooting capabilities.'
    END,
    COALESCE(v_AdditionalInfo, '{}'::jsonb),
    'Production';