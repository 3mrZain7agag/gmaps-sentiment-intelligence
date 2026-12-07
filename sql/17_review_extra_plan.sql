-- Extra review pulls (Dec 2026): coverage of places in H3 cells that had no reviews, plus a small
-- 'lowest_ranking' pilot (stopped on 2026-12-04; its 36 reviews are tagged pull_sort = 'lowest_ranking').
-- One row per (place, sort order) that was already pulled, so a re-run never spends credits twice.
-- Run as the DE/owner role on Supabase. raw.* stays locked for da_reader / ds_user.
CREATE TABLE IF NOT EXISTS raw.review_extra_plan (
    plan_id           BIGSERIAL    PRIMARY KEY,
    place_id          BIGINT       NOT NULL,
    sort_by           TEXT         NOT NULL,      -- lowest_ranking / most_relevant / newest ...
    source_kind       TEXT         NOT NULL,      -- known (already matched on Google) / new
    status            TEXT         NOT NULL,      -- done / not_found / closed / skipped
    google_status     TEXT,
    reviews_returned  INTEGER      NOT NULL DEFAULT 0,
    with_text         INTEGER      NOT NULL DEFAULT 0,
    credits_spent     INTEGER      NOT NULL DEFAULT 0,
    processed_at      TIMESTAMPTZ  NOT NULL DEFAULT now(),
    UNIQUE (place_id, sort_by)
);

-- After the pull, load into core.reviews_fact with the existing transform
-- (safe to re-run: ON CONFLICT (api_review_id) DO NOTHING):
--   \i sql/transforms/20_load_reviews_fact.sql

-- Check what the pull added:
-- SELECT sort_by, source_kind, count(*) AS places, sum(reviews_returned) AS reviews,
--        sum(with_text) AS with_text, sum(credits_spent) AS credits
-- FROM raw.review_extra_plan GROUP BY 1, 2;
