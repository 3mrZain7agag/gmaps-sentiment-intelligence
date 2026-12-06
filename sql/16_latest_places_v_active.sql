-- Active places only (duplicate_of IS NULL) plus a fallback display name.
-- Applied on Supabase on 2026-12-01. Run after 15_osm_cleaning_and_density.sql.
CREATE OR REPLACE VIEW core.latest_places_v AS
SELECT DISTINCT ON (p.place_id)
       p.place_id, p.name, p.category, p.lat, p.lon, p.h3_index,
       a.name_en AS area,
       s.rating, s.reviews_count, s.snapshot_date,
       COALESCE(NULLIF(btrim(p.name), ''),
                'Unnamed ' || p.category || ' #' || p.place_id) AS display_name
FROM core.places_dim p
LEFT JOIN core.dim_areas a ON a.area_id = p.area_id
LEFT JOIN core.fact_place_snapshots s ON s.place_id = p.place_id
WHERE p.duplicate_of IS NULL
ORDER BY p.place_id, s.snapshot_date DESC NULLS LAST;