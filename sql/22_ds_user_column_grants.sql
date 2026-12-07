-- 22_ds_user_column_grants.sql
-- Narrow ds_user's write access to the analysis columns only (applied on 2026-12-07).
-- Before this, ds_user had table-level UPDATE on core.reviews_fact and core.dim_h3_cells, so a bug in the
-- write-back code could overwrite review_text or rating. SELECT grants are not touched.
-- Run as the owner role on Supabase. Safe to re-run.

REVOKE UPDATE ON core.reviews_fact FROM ds_user;
GRANT  UPDATE (sentiment_label, sentiment_score, topic) ON core.reviews_fact TO ds_user;

REVOKE UPDATE ON core.dim_h3_cells FROM ds_user;
GRANT  UPDATE (demand_score, csi, mos, mos_0_100, cluster_label) ON core.dim_h3_cells TO ds_user;

-- ---------------------------------------------------------------- verify (expected values in the comments)
-- SELECT has_column_privilege('ds_user','core.reviews_fact','review_text','UPDATE')     AS text,       -- false
--        has_column_privilege('ds_user','core.reviews_fact','rating','UPDATE')           AS rating,     -- false
--        has_column_privilege('ds_user','core.reviews_fact','sentiment_label','UPDATE')  AS label,      -- true
--        has_column_privilege('ds_user','core.reviews_fact','topic','UPDATE')            AS topic,      -- true
--        has_column_privilege('ds_user','core.dim_h3_cells','mos','UPDATE')              AS mos,        -- true
--        has_column_privilege('ds_user','core.dim_h3_cells','place_count','UPDATE')      AS place_cnt;  -- false
--
-- The SQL editor runs as postgres, which cannot SET ROLE ds_user, so test an actual write by connecting
-- as ds_user.xdhhzfrujoudaleuklxr (BEGIN ... ROLLBACK) or ask the DS to try one update.
