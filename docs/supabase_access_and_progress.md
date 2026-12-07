# Shared Database: Progress (Nov 25 - Dec 7) and How to Use It

Project: **Google Maps Places & Sentiment Intelligence** (Cairo cafés and restaurants)
Owner: Hagag Amr (DE / team leader)

> Passwords are **never** stored in this repo. Each team member receives their own role password privately.

---

## 1. What was done

### Nov 25
- Shared PostgreSQL + PostGIS database created on Supabase (project `gmaps-sentiment`, region `eu-west-1`), with the `schema-v1` tables.
- OpenStreetMap places for the 5 areas loaded: **486 places** (Maadi 180, Nasr City 151, Zamalek 80, New Cairo 52, Sheikh Zayed 23).
- H3 grid (resolution 8) built: **385 cells**; every place is linked to its cell.
- RapidAPI (Local Business Data) tested. Credits are charged **per returned result**, not per call.

### Nov 26
- First review sample: **40 places, 8 per area**, spread over different H3 cells (`raw.review_sample_plan`).
- Places matched on Google by name + coordinates (matches farther than 300 m rejected, closed places skipped).
- Newest reviews pulled (up to 10 per place) and loaded into `core.reviews_fact`. Reviewer identity (name, profile link, id) is **not stored**. The text is the original text (Arabic, English, ...); Google's English translation is kept in `review_text_en`.

### Nov 30 - Dec 1: OSM cleaning (`sql/15`)
- Duplicate places are **flagged, not deleted**: `places_dim.duplicate_of` points to the canonical place.
- Missing names were recovered from alternative OSM tags; places that still have no name are flagged `name_missing`.
- After cleaning: **486 places, 477 active** (`duplicate_of IS NULL`), 34 `name_missing`, 98 occupied H3 cells.
- `core.dim_h3_cells.place_count` and `density` (D) are filled for active places only.
- `core.latest_places_v` now returns active places only, with a `display_name` fallback.

### Dec 3 - 6: more reviews and the key pool
- Extra reviews pulled for places in H3 cells that had none (`ingestion/rapidapi_reviews_extra.py`, sort `newest`), using a pool of RapidAPI keys tracked by **label only** in `raw.api_key_usage`.
- `core.reviews_fact` now holds **647 reviews: 611 unbiased and 36 tagged `lowest_ranking`**.
- The `lowest_ranking` pull was a small pilot. It is biased to 1-star reviews, so it was stopped and those rows are tagged in the new column `core.reviews_fact.pull_sort` (`NULL` = unbiased).
- **Decision (Dec 6): no more API pulls for now.** The data is frozen so the DS and DA can work on a stable base.
- **Dec 7:** `core.v_reviews_unbiased` (`sql/21`) created for the DA, and `ds_user` write access narrowed to the analysis columns (`sql/22`).

### Schema changes (all additive, nothing removed)
| Table | Added |
|---|---|
| `core.reviews_fact` | `api_review_id` (unique, avoids duplicates), `review_text_en`, `pull_sort` |
| `core.places_dim` | `duplicate_of`, `name_missing` |
| `raw.*` | `review_extra_plan`, `api_key_usage` (DE only) |
| `core.gold_set` | gold labels with a `version` column (see section 4) |

---

## 2. Where the data lives

| Object | What it holds |
|---|---|
| `core.dim_areas` | The 5 areas (`area_id`, `area_code`, `name_en`, `name_ar`, `bbox`) |
| `core.places_dim` | One row per place: name, category, `lat`/`lon`, `geom`, `area_id`, `h3_index`, `rapidapi_id`, `duplicate_of`, `name_missing` |
| `core.dim_h3_cells` | One row per H3 cell with the metrics columns (`place_count`, `density`, `demand_score`, `csi`, `mos`, `mos_0_100`, `cluster_label`) |
| `core.reviews_fact` | One row per review (all pulls, including the tagged biased ones) |
| `core.v_reviews_unbiased` | **DA entry point.** Unbiased reviews of active places, with area, category and H3 cell already joined (`sql/21`) |
| `core.latest_places_v` | Active places with their latest rating and review count |
| `core.fact_place_snapshots` | Rating and review count per place per snapshot date |
| `staging.v_reviews_for_model` | **DS entry point.** Review text only (no stars, no labels), all reviews |
| `staging.v_reviews_flat` | Reviews flattened from the raw API JSON, de-duplicated |
| `raw.*` | Untouched source data. Data engineering only |

Join path if you need the tables directly: `reviews_fact.place_id` → `places_dim.place_id` → `places_dim.area_id` → `dim_areas.area_id` (and `places_dim.h3_index` → `dim_h3_cells.h3_index`).

---

## 3. How to connect

| Setting | Value |
|---|---|
| Host | the Supabase pooler host (same as `POSTGRES_HOST` in the team `.env.example`) |
| Port | `5432` |
| Database | `postgres` |
| SSL | required (`sslmode=require`) |
| User (DA) | `da_reader.xdhhzfrujoudaleuklxr` |
| User (DS) | `ds_user.xdhhzfrujoudaleuklxr` |
| Password | sent privately by the team leader |

`xdhhzfrujoudaleuklxr` is the Supabase project reference (the same suffix used in `POSTGRES_USER` in the `.env.example`). The pooler requires the user in the form `role.project_ref`.

Python example (credentials from your own local `.env`, never hard-coded):

```python
import os, psycopg2
from dotenv import load_dotenv

load_dotenv()
conn = psycopg2.connect(
    host=os.environ["POSTGRES_HOST"],
    port=os.environ.get("POSTGRES_PORT", "5432"),
    dbname=os.environ["POSTGRES_DB"],
    user=os.environ["POSTGRES_USER"],       # da_reader.xdhhzfrujoudaleuklxr  or  ds_user.xdhhzfrujoudaleuklxr
    password=os.environ["POSTGRES_PASSWORD"],
    sslmode="require",
)
```

Any SQL client (DBeaver, pgAdmin, Supabase SQL editor with your role) or Power BI / Streamlit can use the same settings.

---

## 4. Permissions

| Role | Can do |
|---|---|
| `da_reader` | Read `core.*` (including `v_reviews_unbiased`) and `staging.v_reviews_flat`. Read-only |
| `ds_user` | Read the same objects plus `staging.v_reviews_for_model`, and **can update only these columns** (`sql/22_ds_user_column_grants.sql`): `sentiment_label`, `sentiment_score`, `topic` in `core.reviews_fact`, and `demand_score`, `csi`, `mos`, `mos_0_100`, `cluster_label` in `core.dim_h3_cells` |
| Team leader | Owns the pipeline, the schema and the raw layer. Loads the Gold Set labels |

**Gold Set.** Labels are kept out of `reviews_fact` and out of reach of the team while the model is built. The DS evaluates through `core.v_gold_eval` (first batch only). A second, blind batch is kept locked until the final evaluation, so the model is never tuned on it.

Any change to formulas or to the schema is discussed with the team before it is applied.

---

## 5. Example queries

**DA: reviews with text per area and language** (unbiased reviews, active places):

```sql
SELECT area, language, count(*) AS reviews
FROM core.v_reviews_unbiased
WHERE has_text
GROUP BY 1, 2
ORDER BY 1, 3 DESC;
```

**DA: review count and average rating per H3 cell** (input for CSI and demand):

```sql
SELECT h3_index, count(*) AS reviews, round(avg(rating), 2) AS avg_rating
FROM core.v_reviews_unbiased
GROUP BY 1;
```

**DS: reviews waiting for sentiment** (all reviews, including the tagged ones, are labelled):

```sql
SELECT m.review_id, m.language, m.review_text, m.review_text_en
FROM staging.v_reviews_for_model m
JOIN core.reviews_fact r ON r.review_id = m.review_id
WHERE r.sentiment_label IS NULL;
```

**DS: writing model output**, one review at a time or in batches:

```sql
UPDATE core.reviews_fact
SET sentiment_label = 'negative', sentiment_score = -0.82, topic = 'wait_time'
WHERE review_id = 123;
```

Allowed `sentiment_label` values: `positive`, `neutral`, `negative`. Topic names are agreed in the NLP meeting.

---

## 6. Things to know before analysing

- **Use `core.v_reviews_unbiased` for CSI and demand.** The 36 `lowest_ranking` reviews are biased to low stars and would pull every score down. Do not query `reviews_fact` directly for metrics unless you add `pull_sort IS NULL` and `duplicate_of IS NULL` yourself.
- **Sample, not the whole market.** Reviews come from a sample of places because of the free API quota. Results are indicators, not absolute truth. On Dec 7 the unbiased data was **611 reviews (269 with text) from 62 places in 60 H3 cells**; re-run the check query inside `sql/21_v_reviews_unbiased.sql` for live counts.
- **Rating-only reviews** (no text) still count for the average rating (CSI) and for activity, but not for sentiment.
- **Demand needs care.** Each place holds at most its 10 newest reviews, so "reviews in the last 90 days" is almost always close to 10. A review-velocity measure (days between the newest and the 10th newest review) is proposed and must be agreed before the DA computes S_demand.
- **Language detection is Google's.** Reviews labelled `en` may include Arabic written in Latin letters (Franco). The Gold Set checks this.
- **Competition may be under-counted:** OpenStreetMap coverage in Egypt can be incomplete. 34 places have no name and cannot be searched on Google.
- **Attribution:** the dashboard and the final slides must credit "© OpenStreetMap contributors".
- Reviewer names and profiles are not stored and must not be added.

---

## 7. Next steps

1. **DE:** run `sql/21_v_reviews_unbiased.sql`; export the second blind Gold batch when the data is final; commit the new SQL and ingestion scripts.
2. **DS:** sentiment on all text reviews through `staging.v_reviews_for_model`; evaluate on `core.v_gold_eval` (per-class report, confusion matrix, star-rating baseline); then topic modelling on the negative reviews.
3. **DA:** pick the dashboard tool (Streamlit or Power BI); split the three DA areas (metrics and SQL, dashboard, quality and delivery); build the first version on `core.v_reviews_unbiased` and `core.dim_h3_cells`.
4. **Team meeting:** S_demand definition (velocity vs 90-day count), the CSI weights, topic names.
5. **Later (Level 2):** weekly refresh with Airflow, using the key pool; more API credits are reserved for it.
