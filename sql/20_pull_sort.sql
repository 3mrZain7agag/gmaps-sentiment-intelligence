-- Tag reviews that came from a non-default sort order (e.g. lowest_ranking) so the DA can exclude them
-- from CSI and the 90-day demand count. Additive change, run as the owner role. Discuss with the DA first.
--
-- How it works: ingestion/rapidapi_reviews_extra.py writes source = '...:business-reviews:<sort_by>' to
-- raw.reviews_raw for every sort other than 'newest'. The view below exposes that as pull_sort and the
-- transform copies it to core.reviews_fact.pull_sort. NULL = unbiased 'newest' pull (or the first pull).

-- 1) New nullable column (existing rows stay NULL = unbiased).
ALTER TABLE core.reviews_fact ADD COLUMN IF NOT EXISTS pull_sort TEXT;

-- 2) Flat view: same columns as before, pull_sort appended at the END (Postgres only allows that with
--    CREATE OR REPLACE VIEW). If a review was fetched both ways, the untagged (unbiased) copy wins.
--    Compare with the live definition first:  SELECT pg_get_viewdef('staging.v_reviews_flat'::regclass, true);
CREATE OR REPLACE VIEW staging.v_reviews_flat AS
SELECT DISTINCT ON (r.value ->> 'review_id')
       rr.source_ref::bigint                                        AS place_id,
       r.value ->> 'review_id'                                      AS api_review_id,
       (r.value ->> 'review_datetime_utc')::timestamptz             AS reviewed_at,
       (r.value ->> 'rating')::integer                              AS rating,
       NULLIF(btrim(r.value ->> 'review_text'), '')                 AS review_text,
       r.value ->> 'review_language'                                AS review_language,
       r.value ->> 'review_text_translated'                         AS review_text_en,
       (r.value ->> 'like_count')::integer                          AS like_count,
       r.value -> 'service_quality'                                 AS service_quality,
       rr.fetched_at,
       NULLIF(split_part(rr.source, ':', 3), '')                    AS pull_sort
FROM raw.reviews_raw rr,
     LATERAL jsonb_array_elements((rr.payload -> 'data') -> 'reviews') AS r(value)
WHERE rr.source LIKE '%business-reviews%'
ORDER BY r.value ->> 'review_id',
         (split_part(rr.source, ':', 3) = '') DESC,   -- untagged copy first
         rr.fetched_at DESC;

-- 3) Load (safe to re-run). New rows carry pull_sort; the UPDATE clears the tag if an untagged copy exists.
INSERT INTO core.reviews_fact
       (place_id, source, review_date, rating, review_text, language, api_review_id, review_text_en, pull_sort)
SELECT v.place_id, 'google_maps', (v.reviewed_at AT TIME ZONE 'UTC')::date, v.rating, v.review_text,
       v.review_language, v.api_review_id, v.review_text_en, v.pull_sort
FROM staging.v_reviews_flat v
WHERE v.rating BETWEEN 1 AND 5
ON CONFLICT (api_review_id) DO NOTHING;

UPDATE core.reviews_fact f
SET pull_sort = NULL
FROM staging.v_reviews_flat v
WHERE v.api_review_id = f.api_review_id AND v.pull_sort IS NULL AND f.pull_sort IS NOT NULL;

-- 4) Rule for the DA: CSI and the 90-day demand count must use  WHERE pull_sort IS NULL.
--    The sentiment model (v_reviews_for_model) still labels ALL reviews, tagged or not.
--    Check:  SELECT pull_sort, count(*) FROM core.reviews_fact GROUP BY 1;
