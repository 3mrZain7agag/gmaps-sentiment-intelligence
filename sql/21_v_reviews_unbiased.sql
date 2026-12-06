-- 21_v_reviews_unbiased.sql
-- One safe entry point for CSI, the 90-day demand count and the dashboard.
-- Run as the owner role on Supabase, after sql/20_pull_sort.sql. Additive: no table is changed.
--
-- What it does for the DA so nobody has to remember the filters:
--   * pull_sort IS NULL        -> drops the biased 'lowest_ranking' pull (36 reviews at the moment)
--   * duplicate_of IS NULL     -> keeps reviews of active places only (see check 1 below)
--   * joins area, category and H3 cell, so no JOIN chain is needed
--   * no gold columns (is_gold, gold_label) and no reviewer identity (never stored)
-- The DS keeps using staging.v_reviews_for_model to label ALL reviews, and writes results to core.reviews_fact.

CREATE OR REPLACE VIEW core.v_reviews_unbiased AS
SELECT r.review_id,
       r.place_id,
       p.h3_index,
       a.name_en AS area,
       p.category,
       r.review_date,
       r.rating,
       (r.review_text IS NOT NULL AND btrim(r.review_text) <> '') AS has_text,
       r.language,
       r.review_text,
       r.review_text_en,
       r.sentiment_label,
       r.sentiment_score,
       r.topic
FROM core.reviews_fact r
JOIN core.places_dim p ON p.place_id = r.place_id
LEFT JOIN core.dim_areas a ON a.area_id = p.area_id
WHERE r.pull_sort IS NULL
  AND p.duplicate_of IS NULL;

-- Supabase may grant new views automatically, but be explicit:
GRANT SELECT ON core.v_reviews_unbiased TO da_reader, ds_user;

-- ---------------------------------------------------------------- checks (run once after creating)
-- 1) Reviews hidden because their place is flagged as a duplicate. Expected 0.
--    If > 0, move those reviews to the canonical place (duplicate_of) before the DA computes metrics.
-- SELECT count(*) FROM core.reviews_fact r JOIN core.places_dim p USING (place_id) WHERE p.duplicate_of IS NOT NULL;
--
-- 2) Counts: view rows should equal unbiased reviews on active places (611 at the time of writing, if check 1 is 0).
-- SELECT count(*) AS in_view,
--        count(*) FILTER (WHERE has_text) AS with_text,
--        count(DISTINCT h3_index) AS cells_with_reviews,
--        count(DISTINCT place_id) AS places_with_reviews
-- FROM core.v_reviews_unbiased;
--
-- 3) Grants (da_reader and ds_user must both appear):
-- SELECT grantee, privilege_type FROM information_schema.role_table_grants
-- WHERE table_schema = 'core' AND table_name = 'v_reviews_unbiased';
