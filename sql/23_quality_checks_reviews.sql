-- 23_quality_checks_reviews.sql
-- Quality checks for reviews, H3 cells and the gold set. Extends sql/14_quality_checks.sql (places only).
-- Read-only (SELECT only). Run as the OWNER role: the gold checks need core.gold_set, which the team cannot read.
-- Output: check_name | violations | status.  Expected: PASS on every check_ row; 'info:' rows are just numbers.
--
-- Not repeated here because the database already enforces them: rating between 1 and 5, sentiment_label values,
-- reviews must point to an existing place (FK), api_review_id unique, one gold row per review.

WITH checks AS (
  -- ---------------------------------------------------------------- reviews
  SELECT 'reviews: on_duplicate_place' AS check_name, count(*) AS violations
  FROM core.reviews_fact r JOIN core.places_dim p ON p.place_id = r.place_id
  WHERE p.duplicate_of IS NOT NULL

  UNION ALL
  SELECT 'reviews: api_review_id_null (cannot be de-duplicated)', count(*)
  FROM core.reviews_fact WHERE api_review_id IS NULL

  UNION ALL
  SELECT 'reviews: review_date_missing', count(*)
  FROM core.reviews_fact WHERE review_date IS NULL

  UNION ALL
  SELECT 'reviews: review_date_in_future_or_before_2010', count(*)
  FROM core.reviews_fact WHERE review_date > current_date OR review_date < DATE '2010-01-01'

  UNION ALL
  SELECT 'reviews: rating_missing', count(*)
  FROM core.reviews_fact WHERE rating IS NULL

  UNION ALL
  SELECT 'reviews: blank_text_stored_as_empty_string (should be NULL)', count(*)
  FROM core.reviews_fact WHERE review_text IS NOT NULL AND btrim(review_text) = ''

  UNION ALL
  SELECT 'reviews: text_without_language', count(*)
  FROM core.reviews_fact
  WHERE btrim(coalesce(review_text, '')) <> '' AND (language IS NULL OR btrim(language) = '')

  UNION ALL
  SELECT 'reviews: place_has_no_h3_cell (review cannot join to a cell)', count(*)
  FROM core.reviews_fact r JOIN core.places_dim p ON p.place_id = r.place_id
  WHERE p.h3_index IS NULL

  UNION ALL
  SELECT 'reviews: sentiment_label_without_score', count(*)
  FROM core.reviews_fact WHERE sentiment_label IS NOT NULL AND sentiment_score IS NULL

  UNION ALL
  SELECT 'reviews: sentiment_on_review_without_text', count(*)
  FROM core.reviews_fact
  WHERE sentiment_label IS NOT NULL AND btrim(coalesce(review_text, '')) = ''

  -- ---------------------------------------------------------------- H3 cells
  UNION ALL
  SELECT 'cells: place_count_differs_from_active_places', count(*)
  FROM core.dim_h3_cells c
  LEFT JOIN (SELECT h3_index, count(*) AS n FROM core.places_dim
             WHERE duplicate_of IS NULL GROUP BY 1) p USING (h3_index)
  WHERE coalesce(c.place_count, 0) <> coalesce(p.n, 0)

  UNION ALL
  SELECT 'cells: density_differs_from_place_count_over_area', count(*)
  FROM core.dim_h3_cells
  WHERE cell_area_km2 > 0 AND density IS DISTINCT FROM ROUND(place_count / cell_area_km2, 2)

  UNION ALL
  SELECT 'cells: mos_0_100_out_of_range', count(*)
  FROM core.dim_h3_cells WHERE mos_0_100 IS NOT NULL AND mos_0_100 NOT BETWEEN 0 AND 100

  UNION ALL
  SELECT 'cells: csi_out_of_range', count(*)
  FROM core.dim_h3_cells WHERE csi IS NOT NULL AND csi NOT BETWEEN 0 AND 100

  -- ---------------------------------------------------------------- gold set (owner role only)
  UNION ALL
  SELECT 'gold: review_on_duplicate_place', count(*)
  FROM core.gold_set g
  JOIN core.reviews_fact r ON r.review_id = g.review_id
  JOIN core.places_dim p ON p.place_id = r.place_id
  WHERE p.duplicate_of IS NOT NULL

  UNION ALL
  SELECT 'gold: language_bucket_differs_from_reviews_fact', count(*)
  FROM core.gold_set g JOIN core.reviews_fact r ON r.review_id = g.review_id
  WHERE g.language_bucket <>
        CASE WHEN lower(coalesce(r.language, '')) LIKE 'ar%' THEN 'ar'
             WHEN lower(coalesce(r.language, '')) LIKE 'en%' THEN 'en'
             ELSE 'other' END

  UNION ALL
  SELECT 'gold: v_gold_eval_rows_differ_from_v2_rows (a later version leaks to the DS)',
         abs((SELECT count(*) FROM core.v_gold_eval) -
             (SELECT count(*) FROM core.gold_set WHERE version = 'v2'))

  UNION ALL
  SELECT 'gold: labels_readable_by_da_or_ds (must be 0)',
         (has_table_privilege('da_reader', 'core.gold_set', 'SELECT')::int
        + has_table_privilege('ds_user',   'core.gold_set', 'SELECT')::int
        + has_table_privilege('da_reader', 'core.v_gold_eval_test', 'SELECT')::int
        + has_table_privilege('ds_user',   'core.v_gold_eval_test', 'SELECT')::int)

  UNION ALL
  SELECT 'gold: ds_can_overwrite_text_or_rating (must be 0)',
         (has_column_privilege('ds_user', 'core.reviews_fact', 'review_text', 'UPDATE')::int
        + has_column_privilege('ds_user', 'core.reviews_fact', 'rating', 'UPDATE')::int)
)
SELECT check_name, violations,
       CASE WHEN violations = 0 THEN 'PASS' ELSE 'FAIL' END AS status
FROM checks

UNION ALL SELECT '---- info (numbers only) ----', NULL, 'INFO'
UNION ALL SELECT 'info: reviews_total', count(*), 'INFO' FROM core.reviews_fact
UNION ALL SELECT 'info: reviews_unbiased (pull_sort IS NULL)', count(*), 'INFO'
  FROM core.reviews_fact WHERE pull_sort IS NULL
UNION ALL SELECT 'info: reviews_with_text', count(*), 'INFO'
  FROM core.reviews_fact WHERE btrim(coalesce(review_text, '')) <> ''
UNION ALL SELECT 'info: text_reviews_with_sentiment (DS progress)', count(*), 'INFO'
  FROM core.reviews_fact WHERE btrim(coalesce(review_text, '')) <> '' AND sentiment_label IS NOT NULL
UNION ALL SELECT 'info: places_with_reviews', count(DISTINCT place_id), 'INFO' FROM core.reviews_fact
UNION ALL SELECT 'info: cells_with_reviews', count(DISTINCT p.h3_index), 'INFO'
  FROM core.reviews_fact r JOIN core.places_dim p ON p.place_id = r.place_id
UNION ALL SELECT 'info: cells_with_places_but_no_reviews', count(*), 'INFO'
  FROM core.dim_h3_cells c
  WHERE c.place_count > 0
    AND NOT EXISTS (SELECT 1 FROM core.places_dim p JOIN core.reviews_fact r ON r.place_id = p.place_id
                    WHERE p.h3_index = c.h3_index)
UNION ALL SELECT 'info: gold_rows_' || version, count(*), 'INFO'
  FROM core.gold_set GROUP BY version;
