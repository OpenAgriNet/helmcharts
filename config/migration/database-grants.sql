\set ON_ERROR_STOP on

-- Keep one provisioning session at a time. CREATE DATABASE runs outside a transaction.
SELECT pg_advisory_lock(1651916001);

DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM (VALUES ('knowledge_provider', 'knowledge_provider'),
                 ('temporal', 'temporal'),
                 ('temporal_visibility', 'temporal')) AS desired(db, owner)
    JOIN pg_database AS existing ON existing.datname = desired.db
    WHERE pg_get_userbyid(existing.datdba) <> desired.owner
  ) THEN
    RAISE EXCEPTION 'A rehearsal database already exists with unexpected ownership';
  END IF;
END
$$;

WITH desired(db, owner) AS (
  VALUES ('knowledge_provider', 'knowledge_provider'),
         ('temporal', 'temporal'),
         ('temporal_visibility', 'temporal')
)
SELECT format('CREATE DATABASE %I OWNER %I', db, owner)
FROM desired
WHERE NOT EXISTS (SELECT FROM pg_database WHERE datname = desired.db)
\gexec

BEGIN;
REVOKE CONNECT, TEMPORARY ON DATABASE knowledge_provider, temporal, temporal_visibility FROM PUBLIC;
REVOKE CONNECT ON DATABASE postgres, template1 FROM PUBLIC;
-- CloudNativePG creates a bootstrap application database even with no app-specific initdb values.
SELECT format('REVOKE CONNECT ON DATABASE %I FROM PUBLIC', datname)
FROM pg_database WHERE datname = 'app'
\gexec
GRANT CONNECT, TEMPORARY ON DATABASE knowledge_provider TO knowledge_provider;
GRANT CONNECT, TEMPORARY ON DATABASE temporal, temporal_visibility TO temporal;
COMMIT;

SELECT pg_advisory_unlock(1651916001);
