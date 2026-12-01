-- 14_quality_checks.sql
-- Quality checks for core.places_dim (run after dedup).
-- Every row returns: check_name | violations | status. Expected: PASS everywhere.
-- Column names are taken from the schema you pasted; geom is assumed SRID 4326.

WITH checks AS (
  SELECT 'dup_osm_key (osm_type, osm_id)' AS check_name,
         (SELECT count(*) FROM (
             SELECT osm_type, osm_id FROM core.places_dim
             GROUP BY 1, 2 HAVING count(*) > 1) x) AS violations

  UNION ALL
  SELECT 'coords_missing_or_outside_cairo_bbox',
         count(*) FROM core.places_dim
         WHERE lat IS NULL OR lon IS NULL
            OR lat NOT BETWEEN 29.85 AND 30.20
            OR lon NOT BETWEEN 30.85 AND 31.60   -- generous box; Sheikh Zayed is ~30.9-31.0

  UNION ALL
  SELECT 'geom_vs_lat_lon_mismatch_over_1m',
         count(*) FROM core.places_dim
         WHERE geom IS NULL
            OR ST_Distance(geom::geography,
                           ST_SetSRID(ST_MakePoint(lon, lat), 4326)::geography) > 1

  UNION ALL
  SELECT 'area_id_null', count(*) FROM core.places_dim WHERE area_id IS NULL

  UNION ALL
  SELECT 'h3_index_null', count(*) FROM core.places_dim WHERE h3_index IS NULL

  UNION ALL
  SELECT 'category_not_cafe_or_restaurant',
         count(*) FROM core.places_dim
         WHERE category IS NULL OR category NOT IN ('cafe', 'restaurant')

  UNION ALL
  SELECT 'duplicate_of_points_to_missing_or_self_or_chain',
         count(*) FROM core.places_dim a
         LEFT JOIN core.places_dim b ON b.place_id = a.duplicate_of
         WHERE a.duplicate_of IS NOT NULL
           AND (b.place_id IS NULL OR a.place_id = a.duplicate_of OR b.duplicate_of IS NOT NULL)

  UNION ALL
  SELECT 'name_missing_flag_inconsistent',
         count(*) FROM core.places_dim
         WHERE name_missing IS DISTINCT FROM (name IS NULL AND duplicate_of IS NULL)
)
SELECT check_name, violations,
       CASE WHEN violations = 0 THEN 'PASS' ELSE 'FAIL' END AS status
FROM checks
UNION ALL
-- info rows (not pass/fail)
SELECT 'info: total_places', count(*), 'INFO' FROM core.places_dim
UNION ALL
SELECT 'info: active_places (duplicate_of IS NULL)', count(*), 'INFO'
FROM core.places_dim WHERE duplicate_of IS NULL
UNION ALL
SELECT 'info: name_missing', count(*), 'INFO' FROM core.places_dim WHERE name_missing;

-- ---------------------------------------------------------------
-- Run these later, once reviews are loaded (column names are guesses; adjust):
--
-- SELECT 'dup_review_id', count(*) FROM (
--   SELECT api_review_id FROM core.reviews_fact
--   GROUP BY 1 HAVING count(*) > 1) x;
--
-- SELECT 'rating_out_of_range', count(*) FROM core.reviews_fact
--  WHERE rating IS NOT NULL AND rating NOT BETWEEN 1 AND 5;
--
-- SELECT 'review_without_place', count(*) FROM core.reviews_fact f
--  LEFT JOIN core.places_dim p ON p.place_id = f.place_id
--  WHERE p.place_id IS NULL;
--
-- SELECT 'review_on_duplicate_place', count(*) FROM core.reviews_fact f
--  JOIN core.places_dim p ON p.place_id = f.place_id
--  WHERE p.duplicate_of IS NOT NULL;
