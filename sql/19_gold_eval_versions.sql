-- Keep the second gold batch hidden from the DS until final evaluation (Dec 2026).
-- core.v_gold_eval is granted to ds_user and joins ALL rows of core.gold_set, so loading new labels would expose them at once.
-- Run as the owner role on Supabase, BEFORE loading the second batch.

-- 0) Check which versions exist now (the first batch was loaded with the default version 'v2'):
--    SELECT version, count(*) FROM core.gold_set GROUP BY 1;

-- 1) DS-facing view: original labels only (same columns, grants are kept by CREATE OR REPLACE).
CREATE OR REPLACE VIEW core.v_gold_eval AS
SELECT g.gold_id, g.review_id, g.language_bucket, g.gold_label, g.gold_topics,
       r.sentiment_label AS predicted_label, r.sentiment_score
FROM core.gold_set g JOIN core.reviews_fact r USING (review_id)
WHERE g.version = 'v2';

-- 2) Locked test view for the second batch. Must NOT be readable by ds_user / da_reader (see 2b).
CREATE OR REPLACE VIEW core.v_gold_eval_test AS
SELECT g.gold_id, g.review_id, g.language_bucket, g.gold_label, g.gold_topics,
       r.sentiment_label AS predicted_label, r.sentiment_score
FROM core.gold_set g JOIN core.reviews_fact r USING (review_id)
WHERE g.version = 'v3_test';

-- 2b) Supabase default privileges grant SELECT on every new view automatically, so the view above was
--     readable by the team right after creation. Revoke it explicitly (done on 2026-12-04):
REVOKE SELECT ON core.v_gold_eval_test FROM da_reader, ds_user;
--     Re-run this REVOKE every time the view is re-created, and verify before loading the v3_test labels:
--     SELECT grantee, privilege_type FROM information_schema.role_table_grants
--     WHERE table_schema = 'core' AND table_name = 'v_gold_eval_test';   -- da_reader / ds_user must NOT appear

-- 3) Grant v_gold_eval_test to ds_user only when the model is final:
--    GRANT SELECT ON core.v_gold_eval_test TO ds_user;
