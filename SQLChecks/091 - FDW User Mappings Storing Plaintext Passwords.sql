/*
    DESCRIPTION:
        1. Move each listed foreign server connection to a login without a stored password:
           client certificates (PostgreSQL 13+), Kerberos delegation (16+) or SCRAM
           pass-through (18+). For certificates, a superuser must also mark the mapping as
           not needing a password.
        2. Then remove the password from the user mapping and confirm that queries through the
           foreign server still work.
        3. Where a password must stay, use a dedicated low-privilege account on the remote
           server and never store it in a mapping for PUBLIC.

    What This Means: one or more Foreign Data Wrapper user mappings (created via
        CREATE USER MAPPING, typically for postgres_fdw or dblink) store a
        plaintext password in their OPTIONS clause. PostgreSQL keeps that
        password unencrypted in the pg_user_mapping catalog. Since the fix for
        CVE-2017-7486 the pg_user_mappings view shows the stored options only
        to the mapped user (when it owns the server or has USAGE on it), to the
        server owner for PUBLIC mappings, and to superusers, and psql's \deu+
        prints them for those roles. The password still sits in plain text in
        the catalog, in backups and dumps of it, and in front of every
        superuser, and a leaked user-mapping password often carries broader
        privileges on the remote side than the local grant implies, turning a
        scoped FDW query permission into a path to remote compromise.

    Business Impact: Passwords for connecting to other databases are stored in readable
        form and copied into backups. If they leak, an attacker may reach those other
        systems, creating breach and audit exposure.

    Recommendations:
        Where possible, avoid storing a password directly in the user mapping:
        use certificate-based authentication for the remote connection, a
        .pgpass file readable only by the postgres OS user, or -- for
        postgres_fdw specifically -- certificate options set by a superuser
        together with password_required 'false' (PostgreSQL 13+), Kerberos
        delegated credentials (PostgreSQL 16+), or SCRAM pass-through
        (PostgreSQL 18+), so the role can connect without a stored password.
        Where a password option must remain, give the remote login only the
        privileges the workload needs, rotate it regularly, and treat \deu+
        output and catalog backups as sensitive. Validate the change with the
        application owner first, in case a workflow depends on the mapping.

    Scope : Database-level
    Category : Security

    More info:
        https://www.postgresql.org/docs/current/sql-createusermapping.html
        https://www.postgresql.org/docs/current/postgres-fdw.html
        https://www.postgresql.org/docs/current/catalog-pg-user-mapping.html
*/

v_AdditionalInfo := (
    WITH offenders AS (
        SELECT
            um.srvname                       AS server_name,
            um.usename                        AS mapped_role,
            pg_get_userbyid(fs.srvowner)      AS server_owner
        FROM pg_catalog.pg_user_mappings um
        JOIN pg_catalog.pg_foreign_server fs ON fs.oid = um.srvid
        WHERE um.umoptions IS NOT NULL
          AND EXISTS (
                SELECT 1
                FROM unnest(um.umoptions) AS opt(kv)
                WHERE kv LIKE 'password=%'
          )
    )
    SELECT CASE
        WHEN NOT EXISTS (SELECT 1 FROM offenders)
            THEN NULL::jsonb
        ELSE jsonb_build_object(
            'FindingReason',
                'One or more foreign data wrapper user mappings store a plaintext password. PostgreSQL keeps it unencrypted in the catalog, where superusers, the server owner (for PUBLIC mappings) and the mapped user can read it, and it travels with every catalog backup.',
            'OffenderCount', (SELECT count(*) FROM offenders),
            'Offenders',
            (
                SELECT jsonb_agg(
                    jsonb_build_object(
                        'ServerName',   server_name,
                        'MappedRole',   mapped_role,
                        'ServerOwner',  server_owner
                    )
                    ORDER BY server_name, mapped_role
                )
                FROM offenders
            )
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
    'Security',
    'Database-level',
    CASE WHEN v_AdditionalInfo IS NULL THEN false ELSE true END,
    3,                                                          -- High
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 2 END,       -- None / Medium
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 2 END,       -- None / Medium
    CASE WHEN v_AdditionalInfo IS NULL THEN 0 ELSE 1 END,       -- None / Low
    CASE
        WHEN v_AdditionalInfo IS NULL
            THEN 'No foreign data wrapper user mapping stores a plaintext password.'
        ELSE
            'Remove the stored password from the listed user mapping(s) where possible (certificate-based auth with password_required=false set by a superuser, a restricted .pgpass file, Kerberos delegated credentials on PostgreSQL 16+, or SCRAM pass-through on PostgreSQL 18+). Where a password must remain, give the remote login only the privileges it needs and rotate it regularly. Validate with the application owner first.'
    END,
    COALESCE(v_AdditionalInfo, '{}'::jsonb),
    'Production';
