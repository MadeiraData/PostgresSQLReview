
/* DESCRIPTION:
        1. Raise max_wal_size (for example to double its current value), so checkpoints
           run on schedule instead of being forced by WAL volume; check the WAL disk has
           room first, as WAL can grow to this size and briefly beyond.
        2. Keep checkpoint_completion_target at 0.9 to spread checkpoint writes, and turn
           on log_checkpoints to see why each one runs; all apply with a reload. On RDS,
           Azure or Cloud SQL, change them in the database parameter group.
        3. The counters are cumulative, so reset the checkpoint statistics after the change
           and judge the result after a normal workday.

   What This Means: checkpoint pressure was detected. PostgreSQL statistics
   show that checkpoints are occurring because WAL volume reaches max_wal_size,
   not only because checkpoint_timeout is reached.

   WHY THIS MATTERS:
   Frequent requested checkpoints can create write spikes, increase I/O
   pressure, reduce throughput, and cause latency instability. This often
   indicates that max_wal_size is too small for the WAL generation rate, or that
   checkpoint tuning and storage performance should be reviewed.

   Business Impact: Heavy writing is forcing the database to run internal housekeeping
       more often than planned, which can cause periodic slowdowns for customers and
       reduce how much work the server can handle at busy times.

   Recommendations:
   Review checkpoint activity (pg_stat_bgwriter on PostgreSQL 16 and earlier,
   pg_stat_checkpointer on PostgreSQL 17 and later) together with max_wal_size,
   checkpoint_timeout, checkpoint_completion_target, log_checkpoints, WAL
   generation rate, and storage latency. Consider increasing max_wal_size if
   checkpoints are frequently requested before checkpoint_timeout is reached.

   Scope : Cluster-level
   Category : Backup

   REFERENCES:
   https://www.postgresql.org/docs/current/monitoring-stats.html
   https://www.postgresql.org/docs/current/runtime-config-wal.html
   https://www.postgresql.org/docs/current/wal-configuration.html
*/

DECLARE
    v_ServerVersionNum integer := current_setting('server_version_num')::integer;
    v_Query            text;
BEGIN
    IF v_ServerVersionNum >= 170000 THEN
        -- PostgreSQL 17+ moved checkpoint counters out of pg_stat_bgwriter and
        -- into the dedicated pg_stat_checkpointer view.
        v_Query := $sql$
            WITH checkpoint_stats AS (
                SELECT
                    cp.num_timed AS checkpoints_timed,
                    cp.num_requested AS checkpoints_req,
                    cp.write_time AS checkpoint_write_time,
                    cp.sync_time AS checkpoint_sync_time,
                    cp.buffers_written AS buffers_checkpoint,
                    bg.buffers_clean,
                    bg.maxwritten_clean,
                    bg.buffers_alloc,
                    cp.stats_reset,
                    CASE
                        WHEN (cp.num_timed + cp.num_requested) > 0
                            THEN round(
                                cp.num_requested::numeric
                                / (cp.num_timed + cp.num_requested)::numeric,
                                4
                            )
                        ELSE 0
                    END AS requested_checkpoint_ratio
                FROM pg_stat_checkpointer cp
                CROSS JOIN pg_stat_bgwriter bg
            )
            SELECT CASE
                WHEN checkpoints_req < 10
                  OR requested_checkpoint_ratio < 0.25
                    THEN NULL::jsonb
                ELSE jsonb_build_object(
                    'CheckpointsTimed',
                        checkpoints_timed,
                    'CheckpointsRequested',
                        checkpoints_req,
                    'RequestedCheckpointRatio',
                        requested_checkpoint_ratio,
                    'CheckpointWriteTimeMs',
                        checkpoint_write_time,
                    'CheckpointSyncTimeMs',
                        checkpoint_sync_time,
                    'BuffersCheckpoint',
                        buffers_checkpoint,
                    'BuffersClean',
                        buffers_clean,
                    'MaxwrittenClean',
                        maxwritten_clean,
                    'BuffersAlloc',
                        buffers_alloc,
                    'StatsReset',
                        stats_reset,
                    'MaxWalSize',
                        current_setting('max_wal_size', true),
                    'CheckpointTimeout',
                        current_setting('checkpoint_timeout', true),
                    'CheckpointCompletionTarget',
                        current_setting('checkpoint_completion_target', true),
                    'LogCheckpoints',
                        current_setting('log_checkpoints', true),
                    'FindingReason',
                        'A significant portion of checkpoints are requested checkpoints, which may indicate checkpoint pressure from WAL volume.'
                )
            END
            FROM checkpoint_stats
        $sql$;
    ELSE
        v_Query := $sql$
            WITH checkpoint_stats AS (
                SELECT
                    checkpoints_timed,
                    checkpoints_req,
                    checkpoint_write_time,
                    checkpoint_sync_time,
                    buffers_checkpoint,
                    buffers_clean,
                    maxwritten_clean,
                    buffers_backend,
                    buffers_backend_fsync,
                    buffers_alloc,
                    stats_reset,
                    CASE
                        WHEN (checkpoints_timed + checkpoints_req) > 0
                            THEN round(
                                checkpoints_req::numeric
                                / (checkpoints_timed + checkpoints_req)::numeric,
                                4
                            )
                        ELSE 0
                    END AS requested_checkpoint_ratio
                FROM pg_stat_bgwriter
            )
            SELECT CASE
                WHEN checkpoints_req < 10
                  OR requested_checkpoint_ratio < 0.25
                    THEN NULL::jsonb
                ELSE jsonb_build_object(
                    'CheckpointsTimed',
                        checkpoints_timed,
                    'CheckpointsRequested',
                        checkpoints_req,
                    'RequestedCheckpointRatio',
                        requested_checkpoint_ratio,
                    'CheckpointWriteTimeMs',
                        checkpoint_write_time,
                    'CheckpointSyncTimeMs',
                        checkpoint_sync_time,
                    'BuffersCheckpoint',
                        buffers_checkpoint,
                    'BuffersClean',
                        buffers_clean,
                    'MaxwrittenClean',
                        maxwritten_clean,
                    'BuffersBackend',
                        buffers_backend,
                    'BuffersBackendFsync',
                        buffers_backend_fsync,
                    'BuffersAlloc',
                        buffers_alloc,
                    'StatsReset',
                        stats_reset,
                    'MaxWalSize',
                        current_setting('max_wal_size', true),
                    'CheckpointTimeout',
                        current_setting('checkpoint_timeout', true),
                    'CheckpointCompletionTarget',
                        current_setting('checkpoint_completion_target', true),
                    'LogCheckpoints',
                        current_setting('log_checkpoints', true),
                    'FindingReason',
                        'A significant portion of checkpoints are requested checkpoints, which may indicate checkpoint pressure from WAL volume.'
                )
            END
            FROM checkpoint_stats
        $sql$;
    END IF;

    EXECUTE v_Query INTO v_AdditionalInfo;
END;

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
    'WAL and Checkpoints',
    'Cluster-level',
    CASE WHEN v_AdditionalInfo IS NULL THEN false ELSE true END,
    3,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 3 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 2 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 2 END,
    CASE
        WHEN v_AdditionalInfo IS NULL
            THEN 'Checkpoint pressure was not detected based on pg_stat_bgwriter requested checkpoint activity.'
        ELSE
            'Review checkpoint pressure and consider increasing max_wal_size or tuning checkpoint behavior if requested checkpoints are frequent.'
    END,
    COALESCE(v_AdditionalInfo, '{}'::jsonb),
    'Production';