-- Loads flattened API reviews into core.reviews_fact. Safe to re-run:
-- api_review_id has a unique index, existing reviews are skipped.
-- review_date is the UTC date of the review.
-- pull_sort (sql/20_pull_sort.sql): NULL = unbiased pull ('newest' or the first pull); 'lowest_ranking' etc. = biased
-- pull that CSI and the 90-day demand count must exclude (WHERE pull_sort IS NULL).
-- Needs the pull_sort column and the updated staging.v_reviews_flat from sql/20_pull_sort.sql.
INSERT INTO core.reviews_fact
       (place_id, source, review_date, rating, review_text, language, api_review_id, review_text_en, pull_sort)
SELECT v.place_id,
       'google_maps',                        -- same source value as the rows already loaded
       (v.reviewed_at AT TIME ZONE 'UTC')::date,
       v.rating,
       v.review_text,
       v.review_language,
       v.api_review_id,
       v.review_text_en,
       v.pull_sort
FROM staging.v_reviews_flat v
WHERE v.rating BETWEEN 1 AND 5
ON CONFLICT (api_review_id) DO NOTHING;

-- If an unbiased (untagged) copy of a review exists, it must not stay tagged.
UPDATE core.reviews_fact f
SET pull_sort = NULL
FROM staging.v_reviews_flat v
WHERE v.api_review_id = f.api_review_id AND v.pull_sort IS NULL AND f.pull_sort IS NOT NULL;

-- Repair (only needed if biased reviews were loaded with the OLD transform, before pull_sort existed):
UPDATE core.reviews_fact f
SET pull_sort = v.pull_sort
FROM staging.v_reviews_flat v
WHERE v.api_review_id = f.api_review_id AND v.pull_sort IS NOT NULL AND f.pull_sort IS DISTINCT FROM v.pull_sort;
