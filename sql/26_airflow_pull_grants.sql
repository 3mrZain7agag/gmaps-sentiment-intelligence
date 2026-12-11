-- sql/26_airflow_pull_grants.sql
-- Extra grants for the Airflow RapidAPI pull task (ingestion/rapidapi_reviews_extra.py).
-- Derived from the statements the script really runs (grep of INSERT / UPDATE / DELETE / TRUNCATE):
--   raw.reviews_raw        INSERT                    (already granted in sql/24)
--   raw.review_extra_plan  INSERT ... ON CONFLICT DO NOTHING
--   raw.api_key_usage      INSERT / UPDATE           (credit bookkeeping per key label)
--   core.places_dim        UPDATE (rapidapi_id)      (already granted in sql/24)
-- The script never runs DELETE or TRUNCATE, so airflow_etl still gets none.
-- This file replaces the commented-out api_key_usage line in sql/24.
--
-- Run as the OWNER role on Supabase. Single transaction: a wrong table name aborts everything.

BEGIN;

GRANT INSERT         ON raw.review_extra_plan TO airflow_etl;
GRANT INSERT, UPDATE ON raw.api_key_usage     TO airflow_etl;

-- Sequences that may have been created after sql/24 (identity / serial columns in raw)
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA raw TO airflow_etl;

COMMIT;

-- Verification: every row must be PASS (violations = 0).
SELECT 'grants: airflow_missing_insert_on_review_extra_plan' AS check_name,
       (NOT has_table_privilege('airflow_etl', 'raw.review_extra_plan', 'INSERT'))::int AS violations,
       CASE WHEN has_table_privilege('airflow_etl', 'raw.review_extra_plan', 'INSERT') THEN 'PASS' ELSE 'FAIL' END AS status
UNION ALL
SELECT 'grants: airflow_missing_insert_update_on_api_key_usage',
       (NOT has_table_privilege('airflow_etl', 'raw.api_key_usage', 'INSERT, UPDATE'))::int,
       CASE WHEN has_table_privilege('airflow_etl', 'raw.api_key_usage', 'INSERT') AND has_table_privilege('airflow_etl', 'raw.api_key_usage', 'UPDATE')
            THEN 'PASS' ELSE 'FAIL' END
UNION ALL
SELECT 'grants: airflow_can_delete_or_truncate_pull_tables (must be 0)',
       (has_table_privilege('airflow_etl', 'raw.review_extra_plan', 'DELETE, TRUNCATE')
     OR has_table_privilege('airflow_etl', 'raw.api_key_usage',     'DELETE, TRUNCATE')
     OR has_table_privilege('airflow_etl', 'raw.reviews_raw',       'DELETE, TRUNCATE'))::int,
       CASE WHEN has_table_privilege('airflow_etl', 'raw.review_extra_plan', 'DELETE, TRUNCATE')
              OR has_table_privilege('airflow_etl', 'raw.api_key_usage',     'DELETE, TRUNCATE')
              OR has_table_privilege('airflow_etl', 'raw.reviews_raw',       'DELETE, TRUNCATE')
            THEN 'FAIL' ELSE 'PASS' END;
