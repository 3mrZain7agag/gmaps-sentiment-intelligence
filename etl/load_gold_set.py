#!/usr/bin/env python3
"""
etl/load_gold_set.py

Load the reviewed gold set CSV into Supabase (run with the de_admin role).

  python etl/load_gold_set.py --csv data/gold_set_final.csv --check-only   # CSV validation only, no DB
  python etl/load_gold_set.py --csv data/gold_set_final.csv --dry-run      # validate + compare with DB, no writes
  python etl/load_gold_set.py --csv data/gold_set_final.csv                # load (one transaction)

What it does:
  1. Validates the CSV against the labeling rules.
  2. Upserts all rows into core.gold_set (including 'unclear').
  3. Does NOT touch core.reviews_fact: the labels live only in core.gold_set, so the DS never sees them
     next to the review text. (It only warns if is_gold / gold_label still hold old values.)

Env (.env, never in git): POSTGRES_HOST, POSTGRES_PORT, POSTGRES_DB, POSTGRES_USER, POSTGRES_PASSWORD
"""
import argparse
import os
import sys

import pandas as pd

LABELS = {"positive", "neutral", "negative", "unclear"}
TOPICS = {"service_speed", "price", "crowding", "cleanliness", "food_quality", "staff_behavior", "other"}
REQUIRED = ["gold_id", "review_id", "language", "review_text", "sentiment_label",
            "complaint_topic", "labeled_by", "notes"]


def bucket(lang):
    lang = (lang or "").lower()
    if lang.startswith("ar"):
        return "ar"
    if lang.startswith("en"):
        return "en"
    return "other"


def validate(df):
    """Return a list of problems (empty list = OK)."""
    errs = []
    missing = [c for c in REQUIRED if c not in df.columns]
    if missing:
        return [f"missing columns: {missing}"]
    for col in ("gold_id", "review_id"):
        dup = df[df[col].duplicated()][col].tolist()
        if dup:
            errs.append(f"duplicate {col}: {dup}")
    bad = df[~df.sentiment_label.isin(LABELS)]
    if len(bad):
        errs.append(f"invalid sentiment_label: {bad.gold_id.tolist()}")
    for _, r in df.iterrows():
        topics = [t.strip() for t in r.complaint_topic.split(",") if t.strip()]
        if set(topics) - TOPICS:
            errs.append(f"{r.gold_id}: unknown topic {set(topics) - TOPICS}")
        if r.sentiment_label == "negative" and not topics:
            errs.append(f"{r.gold_id}: negative without complaint_topic")
        if r.sentiment_label in ("positive", "unclear") and topics:
            errs.append(f"{r.gold_id}: {r.sentiment_label} must not have complaint_topic")
        if bucket(r.language) == "other" and r.sentiment_label != "unclear":
            errs.append(f"{r.gold_id}: language {r.language} is not ar/en, must be unclear")
        if not str(r.review_id).isdigit():
            errs.append(f"{r.gold_id}: bad review_id {r.review_id!r}")
    return errs


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--csv", required=True)
    ap.add_argument("--version", default="v2")
    ap.add_argument("--check-only", action="store_true", help="validate the CSV only (no DB connection)")
    ap.add_argument("--dry-run", action="store_true", help="compare with the DB but write nothing")
    args = ap.parse_args()

    df = pd.read_csv(args.csv, dtype=str, keep_default_na=False, encoding="utf-8-sig")
    errs = validate(df)
    print(f"{len(df)} rows | " + ", ".join(f"{k}={v}" for k, v in df.sentiment_label.value_counts().items()))
    if errs:
        print("CSV problems:\n  " + "\n  ".join(errs))
        sys.exit(1)
    print("CSV validation OK")
    if args.check_only:
        return

    import psycopg2
    import psycopg2.extras
    from dotenv import load_dotenv
    load_dotenv()
    conn = psycopg2.connect(host=os.environ["POSTGRES_HOST"], port=os.environ.get("POSTGRES_PORT", "5432"),
                            dbname=os.environ["POSTGRES_DB"], user=os.environ["POSTGRES_USER"],
                            password=os.environ["POSTGRES_PASSWORD"], sslmode="require")
    cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)

    # Every review_id must exist, and its text must match (guards against a shifted/edited sheet).
    ids = [int(x) for x in df.review_id]
    cur.execute("SELECT review_id, review_text FROM core.reviews_fact WHERE review_id = ANY(%s)", (ids,))
    db = {r["review_id"]: (r["review_text"] or "") for r in cur.fetchall()}
    missing = [i for i in ids if i not in db]
    norm = lambda s: " ".join(str(s).split())
    mismatch = [r.gold_id for _, r in df.iterrows()
                if int(r.review_id) in db and norm(db[int(r.review_id)]) != norm(r.review_text)]
    if missing:
        sys.exit(f"review_ids not found in core.reviews_fact: {missing}")
    if mismatch:
        print(f"WARNING: review_text differs from the DB for {len(mismatch)} rows: {mismatch[:20]}")
        sys.exit("Aborting: fix the sheet or re-export (text must match the DB).")
    print("DB check OK: all review_ids exist and texts match")
    if args.dry_run:
        print("dry-run: nothing written")
        return

    rows = [(r.gold_id, int(r.review_id), r.language, bucket(r.language), r.sentiment_label,
             [t.strip() for t in r.complaint_topic.split(",") if t.strip()],
             r.labeled_by, r.notes or None, args.version) for _, r in df.iterrows()]
    try:
        psycopg2.extras.execute_values(cur, """
            INSERT INTO core.gold_set
              (gold_id, review_id, language, language_bucket, gold_label, gold_topics, labeled_by, notes, version)
            VALUES %s
            ON CONFLICT (gold_id) DO UPDATE SET
              review_id = EXCLUDED.review_id, language = EXCLUDED.language,
              language_bucket = EXCLUDED.language_bucket, gold_label = EXCLUDED.gold_label,
              gold_topics = EXCLUDED.gold_topics, labeled_by = EXCLUDED.labeled_by,
              notes = EXCLUDED.notes, version = EXCLUDED.version, loaded_at = now()
        """, rows)
        cur.execute("SELECT count(*) AS n FROM core.reviews_fact WHERE is_gold OR gold_label IS NOT NULL")
        leftover = cur.fetchone()["n"]
        conn.commit()
    except Exception:
        conn.rollback()
        raise
    n_eval = sum(1 for r in rows if r[4] != "unclear")
    print(f"Loaded {len(rows)} rows into core.gold_set ({n_eval} evaluable, {len(rows) - n_eval} unclear)")
    if leftover:
        print(f"WARNING: {leftover} rows in core.reviews_fact still have is_gold / gold_label set. "
              "Clear them with: UPDATE core.reviews_fact SET is_gold = false, gold_label = NULL "
              "WHERE is_gold OR gold_label IS NOT NULL;")


if __name__ == "__main__":
    main()