-- 15_osm_cleaning_and_density.sql
-- Record of the OSM cleaning done on 2026-11-30 / 2026-12-01.
-- Order matters. Decisions on duplicates were checked by hand on the map.

-- 1) Columns
ALTER TABLE core.places_dim
  ADD COLUMN IF NOT EXISTS duplicate_of int REFERENCES core.places_dim(place_id),
  ADD COLUMN IF NOT EXISTS name_missing boolean DEFAULT false;

-- 2) Recover names from alternative OSM tags (name:en, name:fr, name:es)
WITH t AS (
  SELECT p.place_id,
         COALESCE(r.payload->'tags'->>'name:en',
                  r.payload->'tags'->>'name:fr',
                  r.payload->'tags'->>'name:es') AS alt_name
  FROM core.places_dim p
  JOIN raw.osm_places_raw r
    ON (r.payload->>'id')::bigint = p.osm_id
   AND r.payload->>'type' = p.osm_type
  WHERE p.name IS NULL
)
UPDATE core.places_dim p
SET name_en = COALESCE(p.name_en, t.alt_name),
    name    = t.alt_name
FROM t
WHERE p.place_id = t.place_id AND t.alt_name IS NOT NULL;

-- 3) Duplicates (duplicate_of -> canonical place_id). Rows are flagged, not deleted.
UPDATE core.places_dim SET duplicate_of = 441 WHERE place_id = 433;  -- افندينا
UPDATE core.places_dim SET duplicate_of = 8   WHERE place_id = 258;  -- أبو السيد (ar/en)
UPDATE core.places_dim SET duplicate_of = 337 WHERE place_id = 338;  -- Arirang
UPDATE core.places_dim SET duplicate_of = 117 WHERE place_id = 116;
UPDATE core.places_dim SET duplicate_of = 224 WHERE place_id = 313;  -- Costa
UPDATE core.places_dim SET duplicate_of = 257 WHERE place_id = 483;
UPDATE core.places_dim SET duplicate_of = 466 WHERE place_id = 465;
UPDATE core.places_dim SET duplicate_of = 296 WHERE place_id = 297;  -- ورد الشام (OSM location looks wrong)
UPDATE core.places_dim SET duplicate_of = 396 WHERE place_id = 395;  -- 396 is in review_sample_plan
-- 429 / 464: left as is (probably a mall with several restaurants)

-- 4) Missing-name flag (duplicates do not count)
UPDATE core.places_dim SET name_missing = (name IS NULL AND duplicate_of IS NULL);

-- 5) H3 cell metrics: competitor count and density (active places only)
UPDATE core.dim_h3_cells c
SET place_count = (SELECT count(*) FROM core.places_dim p
                   WHERE p.h3_index = c.h3_index AND p.duplicate_of IS NULL);

UPDATE core.dim_h3_cells
SET density = ROUND(place_count / cell_area_km2, 2),
    metrics_at = now();

-- 6) The temporary view is no longer needed (dim_h3_cells is the single source)
DROP VIEW IF EXISTS core.v_cell_density;

-- Expected after running: 486 places, 477 active, 34 name_missing, 98 occupied cells,
-- max density 64.56. Then run 14_quality_checks.sql.
