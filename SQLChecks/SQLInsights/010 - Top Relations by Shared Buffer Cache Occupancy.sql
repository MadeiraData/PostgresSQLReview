/*
    INSIGHT: Top Relations by Shared Buffer Cache Occupancy

    What This Shows: The relations in the current database occupying the most
        buffers in PostgreSQL's shared buffer pool right now, read from
        pg_buffercache - a live snapshot of what is actually cached in memory,
        not a historical read/hit counter. Up to 15 rows.

    How To Read It: buffers is the number of 8 KB (or whatever block_size is
        configured) buffer slots this relation currently holds in the main data
        fork only (the free-space map, visibility map and init forks are
        excluded so the count reflects actual row data). cached_bytes_pretty and
        pct_of_buffer_pool scale that to size and to a share of the whole pool
        (buffer_pool_total_buffers counts every slot in the pool, used or free,
        read live from pg_buffercache rather than parsed from the shared_buffers
        GUC, so it stays accurate even where the two could otherwise drift on
        rounding). dirty_buffers counts slots modified but not yet written back
        to disk; sustained high dirty_buffers on a hot table can signal
        checkpoint or background-writer pressure. avg_usagecount (0-5) is the
        clock-sweep popularity score bufmgr uses to pick eviction candidates -
        low values mean the relation's pages are first in line to be evicted
        under memory pressure. This is a point-in-time snapshot (pg_buffercache
        takes a brief lightweight lock per partition while scanning), not a
        cumulative counter, so two consecutive runs can legitimately differ as
        the workload changes. pg_buffercache spans the whole cluster; this query
        includes the connected database's own relations plus shared catalogs
        (reldatabase = 0, visible from every database, for example pg_database
        or pg_authid) but excludes per-database relations belonging to any other
        individual database. Relation names are resolved with
        pg_relation_filenode(oid) rather than pg_class.relfilenode, because a
        handful of core catalogs are "mapped" relations whose pg_class.relfilenode
        is always 0 - pg_relation_filenode() is the function that knows how to
        look those up via the relation mapper.

    Recommended Actions:
        1. Compare this list against your known working-set tables and indexes
           - a large, unexpected occupant is a candidate for application
           access-pattern review or a shared_buffers sizing conversation.
        2. For a relation with high buffers but low avg_usagecount, expect it to
           be evicted soon; if it is business-critical and frequently re-read
           from disk afterward, that points at memory pressure.
        3. For a relation with persistently high dirty_buffers, correlate with
           pg_stat_bgwriter and checkpoint frequency - the background writer or
           checkpointer may be lagging behind the write rate.
        4. Re-run after a workload or shared_buffers change to see the cache
           composition shift; this view holds no history of its own.

    Requires Extension : pg_buffercache
    Requirements : none beyond the extension. Querying pg_buffercache requires
        superuser or membership in the pg_monitor role (access is revoked from
        PUBLIC by default).
    Scope : Cluster/database-level
    Topic Area : Cache and IO
    Row Limit : 15

    More info:
        https://www.postgresql.org/docs/current/pgbuffercache.html
*/
WITH current_db AS
(
    SELECT oid AS dboid
    FROM   pg_database
    WHERE  datname = current_database()
),
pool AS
(
    SELECT count(*)::bigint AS buffer_pool_total_buffers
    FROM   pg_buffercache
),
occ AS
(
    SELECT
        b.relfilenode,
        count(*)::bigint                             AS buffers,
        count(*) FILTER (WHERE b.isdirty)::bigint     AS dirty_buffers,
        round(avg(b.usagecount)::numeric, 2)          AS avg_usagecount
    FROM   pg_buffercache b
    CROSS JOIN current_db d
    WHERE  b.relforknumber = 0
       AND b.reldatabase IN (0, d.dboid)
    GROUP  BY b.relfilenode
),
classmap AS
(
    SELECT
        c.relname,
        c.relnamespace,
        c.relkind,
        pg_relation_filenode(c.oid) AS filenode
    FROM   pg_class c
    WHERE  c.relkind IN ('r', 'i', 't', 'm', 'p', 'I')
),
named AS
(
    SELECT
        o.relfilenode,
        o.buffers,
        o.dirty_buffers,
        o.avg_usagecount,
        n.nspname  AS schema_name,
        cm.relname AS relation_name,
        cm.relkind AS relkind
    FROM   occ o
    LEFT JOIN classmap cm    ON cm.filenode = o.relfilenode
    LEFT JOIN pg_namespace n ON n.oid = cm.relnamespace
),
ranked AS
(
    SELECT
        na.*,
        (SELECT buffer_pool_total_buffers FROM pool)                       AS buffer_pool_total_buffers,
        row_number() OVER (ORDER BY na.buffers DESC, na.relfilenode)       AS rnk
    FROM   named na
)
SELECT
    r.rnk::int                                                          AS rank,
    COALESCE(r.schema_name, '(unresolved)')                             AS schema_name,
    COALESCE(r.relation_name, '(relfilenode ' || r.relfilenode || ')')  AS relation_name,
    CASE r.relkind
        WHEN 'r' THEN 'table'
        WHEN 'i' THEN 'index'
        WHEN 't' THEN 'toast'
        WHEN 'm' THEN 'materialized view'
        WHEN 'p' THEN 'partitioned table'
        WHEN 'I' THEN 'partitioned index'
        ELSE 'other/unresolved'
    END                                                                  AS relation_kind,
    r.buffers                                                           AS buffers,
    pg_size_pretty(r.buffers * current_setting('block_size')::bigint)   AS cached_bytes_pretty,
    round((100 * r.buffers::numeric
           / NULLIF(r.buffer_pool_total_buffers, 0)), 2)                AS pct_of_buffer_pool,
    r.dirty_buffers                                                     AS dirty_buffers,
    r.avg_usagecount                                                    AS avg_usagecount,
    CASE
        WHEN r.relation_name IS NULL
            THEN 'relfilenode has no matching pg_class row in this database (dropped, or reused by a rewrite such as VACUUM FULL/CLUSTER/TRUNCATE).'
    END                                                                  AS notes
FROM   ranked r
WHERE  r.rnk <= 15

UNION ALL

SELECT
    NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL,
    'No relations currently occupy a buffer in the shared buffer pool for this database (empty cache, or nothing accessed yet since the last restart).'
WHERE  NOT EXISTS (SELECT 1 FROM occ)

ORDER BY rank;
