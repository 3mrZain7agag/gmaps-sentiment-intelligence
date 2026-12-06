-- RapidAPI key pool bookkeeping (Dec 2026). Stores key LABELS only, never the keys themselves.
-- Run as the DE/owner role on Supabase. raw.* stays locked for da_reader / ds_user.
CREATE TABLE IF NOT EXISTS raw.api_key_usage (
    key_label            TEXT         PRIMARY KEY,            -- e.g. HAGAG, ALI, ROZAN (the suffix of RAPIDAPI_KEY_<LABEL> in .env)
    provider             TEXT         NOT NULL DEFAULT 'rapidapi_local_business_data',
    quota_limit          INTEGER      NOT NULL DEFAULT 500,   -- monthly "businesses" quota of the plan
    last_remaining       INTEGER,                             -- from the X-RateLimit-Businesses-Remaining header (NULL = never used)
    reset_at             TIMESTAMPTZ,                         -- from X-RateLimit-Businesses-Reset; after this the quota is assumed full again
    credits_spent_total  INTEGER      NOT NULL DEFAULT 0,     -- credits spent through ingestion/rapidapi_reviews_extra.py
    status               TEXT         NOT NULL DEFAULT 'active'
                         CHECK (status IN ('active', 'exhausted', 'rejected')),
    last_used_at         TIMESTAMPTZ,
    updated_at           TIMESTAMPTZ  NOT NULL DEFAULT now()
);

-- Which key pulled which place (the key itself is never stored).
ALTER TABLE raw.review_extra_plan ADD COLUMN IF NOT EXISTS key_label TEXT;

-- Optional: seed the old key with what the last run showed (5 left, quota resets in ~22 days).
-- Or do it from the script:  python ingestion/rapidapi_reviews_extra.py --set-remaining HAGAG 5 --reset-days 22
