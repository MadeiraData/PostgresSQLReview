
/* DESCRIPTION:
        1. For each listed table, find columns that are unique and never null and make them
           the primary key, so every row can be identified reliably (build the unique index
           online first to keep the table lock short).
        2. If no such columns exist, add a new auto-numbered (identity) column as the key.
        3. Agree each change with the application team and use a maintenance window: adding
           a new key column rewrites the table and blocks access to it while it runs.

   What This Means: user tables exist without a primary key.

   WHY THIS MATTERS:
   Tables without a primary key can allow duplicate or hard-to-identify rows,
   complicate application logic, replication, change tracking, data cleanup,
   and foreign key relationships. Primary keys also provide a clear row identity
   for operational and maintenance tasks.

   Business Impact: Some business records have no guaranteed unique identity, so
       duplicate or mixed-up records can creep in, data clean-up and fixes become
       harder, and future system changes or migrations may take longer.

   Recommendations:
   Review each table and define an appropriate primary key. If a natural key is
   not available, consider adding a surrogate key such as bigint identity or UUID,
   depending on application requirements.

   Scope : Database-level
   Category : Performance

   REFERENCES:
   https://www.postgresql.org/docs/current/ddl-constraints.html
   https://www.postgresql.org/docs/current/ddl-identity-columns.html
*/

v_AdditionalInfo := (
    WITH user_tables_without_pk AS (
        SELECT
            nsp.nspname AS schema_name,
            cls.relname AS table_name,
            cls.relkind AS relation_kind,
            pg_total_relation_size(cls.oid) AS table_size_bytes,
            COALESCE(st.n_live_tup, 0) AS estimated_live_rows
        FROM pg_class cls
        JOIN pg_namespace nsp
            ON nsp.oid = cls.relnamespace
        LEFT JOIN pg_stat_user_tables st
            ON st.relid = cls.oid
        WHERE cls.relkind IN ('r', 'p')
          AND nsp.nspname NOT IN ('pg_catalog', 'information_schema')
          AND nsp.nspname NOT LIKE 'pg\_temp\_%' ESCAPE '\'
          AND nsp.nspname NOT LIKE 'pg\_toast%' ESCAPE '\'
          AND cls.relname NOT LIKE 'pg\_review\_%' ESCAPE '\'
          AND NOT EXISTS (
              SELECT 1
              FROM pg_constraint con
              WHERE con.conrelid = cls.oid
                AND con.contype = 'p'
          )
    )
    SELECT CASE
        WHEN NOT EXISTS (SELECT 1 FROM user_tables_without_pk)
            THEN NULL::jsonb
        ELSE jsonb_build_object(
            'UserTablesWithoutPrimaryKey',
            (
                SELECT jsonb_agg(
                    jsonb_build_object(
                        'SchemaName', schema_name,
                        'TableName', table_name,
                        'RelationKind', relation_kind,
                        'EstimatedLiveRows', estimated_live_rows,
                        'TableSizeBytes', table_size_bytes
                    )
                    ORDER BY table_size_bytes DESC
                )
                FROM user_tables_without_pk
            ),
            'FindingReason',
            'One or more user tables do not have a primary key.'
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
    'Data Modeling',
    'Database-level',
    CASE WHEN v_AdditionalInfo IS NULL THEN false ELSE true END,
    2,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 1 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 1 END,
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 1 END,
    CASE
        WHEN v_AdditionalInfo IS NULL
            THEN 'All user tables have primary keys.'
        ELSE
            'Review user tables without primary keys and add an appropriate primary key where application design allows.'
    END,
    COALESCE(v_AdditionalInfo, '{}'::jsonb),
    'Production';