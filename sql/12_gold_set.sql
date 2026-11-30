-- Gold set (hand-labeled reviews) lives in its own table so it can never be overwritten.
-- ds_user has UPDATE on core.reviews_fact, therefore the source of truth is core.gold_set (read-only for the team).
-- core.reviews_fact.is_gold / gold_label are NOT used (kept empty) so labels never sit next to review text.
CREATE TABLE IF NOT EXISTS core.gold_set (
    gold_id         TEXT        PRIMARY KEY,                       -- G001 ...
    review_id       BIGINT      NOT NULL UNIQUE REFERENCES core.reviews_fact(review_id),
    language        TEXT,
    language_bucket TEXT        NOT NULL CHECK (language_bucket IN ('ar', 'en', 'other')),
    gold_label      TEXT        NOT NULL CHECK (gold_label IN ('positive', 'neutral', 'negative', 'unclear')),
    gold_topics     TEXT[]      NOT NULL DEFAULT '{}',             -- only for negative / neutral with a complaint
    labeled_by      TEXT,
    notes           TEXT,
    version         TEXT        NOT NULL DEFAULT 'v2',
    loaded_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);

GRANT SELECT ON core.gold_set TO da_reader, ds_user;
