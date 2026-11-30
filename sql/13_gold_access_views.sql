-- Keeps the gold labels away from the DS while she builds the model (run as postgres on Supabase).

-- 1) What the DS pulls for the model: text only, no stars, no labels.
CREATE OR REPLACE VIEW staging.v_reviews_for_model AS
SELECT review_id, language, review_text, review_text_en
FROM core.reviews_fact
WHERE review_text IS NOT NULL AND btrim(review_text) <> '';
GRANT SELECT ON staging.v_reviews_for_model TO ds_user;

-- 2) Labels are not stored in reviews_fact.
UPDATE core.reviews_fact SET is_gold = false, gold_label = NULL WHERE is_gold OR gold_label IS NOT NULL;

-- 3) No direct access to the gold table for the team.
REVOKE SELECT ON core.gold_set FROM da_reader, ds_user;

-- 4) Evaluation view: granted to ds_user only when the evaluation is allowed.
CREATE OR REPLACE VIEW core.v_gold_eval AS
SELECT g.gold_id, g.review_id, g.language_bucket, g.gold_label, g.gold_topics,
       r.sentiment_label AS predicted_label, r.sentiment_score
FROM core.gold_set g JOIN core.reviews_fact r USING (review_id);
-- GRANT SELECT ON core.v_gold_eval TO ds_user;   -- already granted on 2026-11-30
