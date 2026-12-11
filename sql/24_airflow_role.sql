-- sql/24_airflow_role.sql
-- Least-privilege role for the Airflow ELT. Airflow connects as airflow_etl,
-- never as de_admin / postgres. Worst case for a bad run: extra rows get
-- inserted. It cannot delete, truncate, drop, or touch the gold labels.
--
-- Run once on Supabase (SQL Editor). It runs as a single transaction, so a
-- wrong table name aborts everything and nothing is half-applied.
--
-- STEP 0 (run separately, do NOT save the password in the repo):
--   CREATE ROLE airflow_etl LOGIN PASSWORD '<paste-a-long-random-password>';
-- Then put the password only in airflow/.env (git-ignored).

BEGIN;

-- Guard rails on the role itself. CREATE ROLE already defaults to NOSUPERUSER,
-- NOCREATEDB, NOCREATEROLE, NOBYPASSRLS (and Supabase's postgres role is not a
-- real superuser, so it cannot ALTER those attributes). The check at the end
-- of this file verifies them instead.
ALTER ROLE airflow_etl CONNECTION LIMIT 5;
ALTER ROLE airflow_etl SET statement_timeout = '5min';

-- Start from zero (Supabase default privileges can auto-grant on new objects)
REVOKE ALL ON ALL TABLES    IN SCHEMA raw, staging, core FROM airflow_etl;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA raw, staging, core FROM airflow_etl;

GRANT USAGE ON SCHEMA raw, staging, core TO airflow_etl;

-- Read everything (needed for transforms and the quality checks)
GRANT SELECT ON ALL TABLES IN SCHEMA raw, staging, core TO airflow_etl;

-- Append-only writes. Adjust to the tables the DAG really writes to.
GRANT INSERT ON
    raw.osm_places_raw,
    raw.reviews_raw,
    core.places_dim,
    core.reviews_fact,
    core.fact_place_snapshots
TO airflow_etl;

-- Narrow UPDATEs (column level). Extend only if a task fails with
-- "permission denied" and the update is really needed.
GRANT UPDATE (rapidapi_id)                        ON core.places_dim    TO airflow_etl;
GRANT UPDATE (place_count, density, metrics_at)   ON core.dim_h3_cells  TO airflow_etl;

-- Serial/identity columns need their sequences for INSERT
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA raw, core TO airflow_etl;

-- Key-pool bookkeeping (credits per key). Uncomment once the table exists:
-- GRANT INSERT, UPDATE ON raw.api_key_usage TO airflow_etl;

-- No access at all to anything gold-related (tables and views)
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT n.nspname, c.relname
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname IN ('raw', 'staging', 'core')
      AND c.relkind IN ('r', 'p', 'v', 'm')
      AND c.relname ILIKE '%gold%'
  LOOP
    EXECUTE format('REVOKE ALL ON %I.%I FROM airflow_etl', r.nspname, r.relname);
  END LOOP;
END $$;

COMMIT;


-- ---------------------------------------------------------------------------
-- Verification: same output shape as sql/23 (check_name, violations, status).
-- Run now; later paste the rows into sql/23. Every row must be PASS.
-- ---------------------------------------------------------------------------
WITH tbl AS (
  SELECT c.oid, n.nspname, c.relname, c.relkind
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname IN ('raw', 'staging', 'core') AND c.relkind IN ('r', 'p', 'v', 'm')
),
checks AS (
  SELECT 'airflow: can_delete_or_truncate_any_table (must be 0)' AS check_name,
         count(*) FILTER (WHERE relkind IN ('r', 'p')
           AND has_table_privilege('airflow_etl', oid, 'DELETE, TRUNCATE')) AS violations
  FROM tbl
  UNION ALL
  SELECT 'airflow: can_touch_gold_tables_or_views (must be 0)',
         count(*) FILTER (WHERE relname ILIKE '%gold%'
           AND has_table_privilege('airflow_etl', oid, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE'))
  FROM tbl
  UNION ALL
  SELECT 'airflow: can_overwrite_review_text_or_rating (must be 0)',
         (has_column_privilege('airflow_etl', 'core.reviews_fact', 'review_text', 'UPDATE')
          OR has_column_privilege('airflow_etl', 'core.reviews_fact', 'rating', 'UPDATE'))::int
  UNION ALL
  SELECT 'airflow: role_is_superuser_or_bypassrls (must be 0)',
         count(*) FROM pg_roles
         WHERE rolname = 'airflow_etl' AND (rolsuper OR rolbypassrls OR rolcreatedb OR rolcreaterole)
)
SELECT check_name, violations,
       CASE WHEN violations = 0 THEN 'PASS' ELSE 'FAIL' END AS status
FROM checks;
