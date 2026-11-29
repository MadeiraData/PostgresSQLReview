/*
    DESCRIPTION:
        1. Fix the application code that leaves transactions open, so it commits or rolls back
           promptly and never waits on users or remote calls inside a transaction.
        2. Set idle_in_transaction_session_timeout to about 10 minutes (server-wide or per role)
           so such sessions are closed automatically; a reload is enough. On RDS, Aurora, Azure
           or Cloud SQL, change it in the database parameter group.
        3. Agree the value with the application team first: a closed session rolls back its
           open work.

        What This Means: sessions are idle while holding an open transaction.
        This can block vacuum cleanup, hold locks, and increase bloat risk.

    Business Impact: Application sessions are holding work open without finishing it, which
        can block other users' changes and routine cleanup, leading to stuck screens,
        failed updates and a database that slowly grows and slows down.

    Recommendations:
        Review the application/session behavior and close transactions promptly.
        Consider idle_in_transaction_session_timeout after validating application impact.

    Scope : Database-level
    Category : Performance

    More info:
        https://www.postgresql.org/docs/current/monitoring-stats.html
        https://www.postgresql.org/docs/current/runtime-config-client.html
*/

v_AdditionalInfo :=
(
    WITH idle_transactions AS
    (
        SELECT
            pid AS ProcessId,
            usename AS UserName,
            datname AS DatabaseName,
            application_name AS ApplicationName,
            client_addr::text AS ClientAddress,
            state AS SessionState,
            xact_start AS TransactionStartTime,
            now() - xact_start AS TransactionDuration,
            wait_event_type AS WaitEventType,
            wait_event AS WaitEvent,
            left(query, 500) AS QuerySample
        FROM pg_stat_activity
        WHERE pid <> pg_backend_pid()
          AND backend_type = 'client backend'
          AND state = 'idle in transaction'
          AND xact_start IS NOT NULL
          AND now() - xact_start > interval '5 minutes'
        ORDER BY xact_start ASC
        LIMIT 50
    )
    SELECT
        CASE
            WHEN COUNT(*) = 0
                THEN NULL::jsonb
            ELSE
                jsonb_build_object
                (
                    'Threshold', '5 minutes',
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
                            'TransactionStartTime', TransactionStartTime,
                            'TransactionDuration', TransactionDuration,
                            'WaitEventType', WaitEventType,
                            'WaitEvent', WaitEvent,
                            'QuerySample', QuerySample
                        )
                        ORDER BY TransactionStartTime ASC
                    )
                )
        END
    FROM idle_transactions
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
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 3 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 1 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 2 END,
    CASE
        WHEN v_AdditionalInfo IS NULL
            THEN 'No idle-in-transaction sessions above the threshold were detected.'
        ELSE
            'Investigate sessions that remain idle inside open transactions. Consider application fixes and a controlled idle_in_transaction_session_timeout configuration if appropriate.'
    END,
    COALESCE(v_AdditionalInfo, '{}'::jsonb),
    'Production/Development';

