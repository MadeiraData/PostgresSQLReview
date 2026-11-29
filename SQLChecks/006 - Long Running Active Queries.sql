/*
    DESCRIPTION:
        1. Review each long-running query with its owner: check its plan and add a missing index
           or rewrite it; if it is waiting on a lock, deal with the blocking session instead.
        2. Cancel a runaway query only after the owner agrees; its work is rolled back.
        3. Set statement_timeout per application role (for example 30 minutes) to stop future
           runaways automatically; avoid a server-wide value, which also cuts off maintenance.

        What This Means: active queries are running longer than the configured threshold.
        Long-running queries may consume resources and delay other workload.

    Business Impact: Requests running for over half an hour tie up server capacity and can
        delay other work, so customers and reports may see slow responses; some may be
        stuck jobs that never finish usefully.

    Recommendations:
        Review query purpose, execution plan, wait events, and application behavior.
        Do not terminate sessions automatically without business validation.

    Scope : Database-level
    Category : Performance

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html
*/

v_AdditionalInfo :=
(
    WITH long_running_queries AS
    (
        SELECT
            pid AS ProcessId,
            usename AS UserName,
            datname AS DatabaseName,
            application_name AS ApplicationName,
            client_addr::text AS ClientAddress,
            state AS SessionState,
            wait_event_type AS WaitEventType,
            wait_event AS WaitEvent,
            query_start AS QueryStartTime,
            now() - query_start AS QueryDuration,
            left(query, 500) AS QuerySample
        FROM pg_stat_activity
        WHERE pid <> pg_backend_pid()
          AND backend_type = 'client backend'
          AND state = 'active'
          AND query_start IS NOT NULL
          AND now() - query_start > interval '30 minutes'
        ORDER BY query_start ASC
        LIMIT 50
    )
    SELECT
        CASE
            WHEN COUNT(*) = 0
                THEN NULL::jsonb
            ELSE
                jsonb_build_object
                (
                    'Threshold', '30 minutes',
                    'Sessions',
                    jsonb_agg
                    (
                        jsonb_build_object
                        (
                            'ProcessId', ProcessId,
                            'UserName', UserName,
                            'DatabaseName', DatabaseName,
                            'ApplicationName', ApplicationName,
                            'ClientAddress', ClientAddress,
                            'SessionState', SessionState,
                            'WaitEventType', WaitEventType,
                            'WaitEvent', WaitEvent,
                            'QueryStartTime', QueryStartTime,
                            'QueryDuration', QueryDuration,
                            'QuerySample', QuerySample
                        )
                        ORDER BY QueryStartTime ASC
                    )
                )
        END
    FROM long_running_queries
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
    'Concurrency',
    'Cluster/session-level',
    CASE WHEN v_AdditionalInfo IS NULL THEN false ELSE true END,
    3,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 2 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 1 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 1 END,
    CASE
        WHEN v_AdditionalInfo IS NULL
            THEN 'No long-running active queries above the threshold were detected.'
        ELSE
            'Review long-running active queries, their wait events, execution plans, and application context. Terminate sessions only after business validation.'
    END,
    COALESCE(v_AdditionalInfo, '{}'::jsonb),
    'Production/Development';

