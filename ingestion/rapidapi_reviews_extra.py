"""
ingestion/rapidapi_reviews_extra.py

Extra review pull (coverage of H3 cells without reviews, or deeper pulls) with a ROTATING POOL OF RAPIDAPI KEYS.
Raw JSON goes untouched (authors scrubbed) into raw.reviews_raw exactly like rapidapi_reviews.py, so
staging.v_reviews_flat and sql/transforms/20_load_reviews_fact.sql pick it up unchanged.

Credits are charged per RETURNED result (search limit=1 -> 1 credit, reviews limit=N -> N credits).

KEYS (in .env, never in git). One variable per key, the suffix is the label that shows up in logs and in the DB:
    RAPIDAPI_KEY_HAGAG=...
    RAPIDAPI_KEY_ALI=...
    RAPIDAPI_KEY_ROZAN=...
    RAPIDAPI_KEY_ORDER=HAGAG,ALI,ROZAN      # optional: priority order (keys not listed come after, alphabetically)
    RAPIDAPI_KEY_RESERVED=HABIBA,ROZAN      # optional: keys this script must NEVER use (kept for Airflow)
Keys are never printed or stored in the DB, only their labels. Remaining credits per key are tracked in
raw.api_key_usage (sql/18_api_key_usage.sql) from the X-RateLimit-Businesses-* response headers. The script
uses the first key with enough credits, moves to the next when one runs out, and treats a key as full again
after its quota reset time.

Places:
  --source known   places already matched on Google (first pull or an earlier extra pull): reviews call only.
                   NOT with --sort-by newest (it would re-pull reviews you already have): the script refuses unless --allow-repeat.
                   With --sort-by lowest_ranking the reviews are BIASED to low stars: they are tagged
                   (pull_sort) and must be excluded from CSI / demand (sql/20_pull_sort.sql).
  --source new     one named place per H3 cell that has places but no reviews: 1 search credit + N review credits.

Usage:
  python ingestion/rapidapi_reviews_extra.py --status
  python ingestion/rapidapi_reviews_extra.py --set-remaining HAGAG 5 --reset-days 22     # seed a key you already used
  python ingestion/rapidapi_reviews_extra.py --source new --sort-by newest --dry-run
  python ingestion/rapidapi_reviews_extra.py --source new --sort-by newest --max-credits 150
  python ingestion/rapidapi_reviews_extra.py --reactivate ALI                            # after fixing a 'rejected' key

Env: POSTGRES_HOST, POSTGRES_PORT, POSTGRES_DB, POSTGRES_USER, POSTGRES_PASSWORD (DE/owner role: it writes raw.*)
"""
import argparse
import json
import os
import sys
import time
from collections import Counter
from datetime import datetime, timedelta, timezone

import psycopg2
import psycopg2.extras
import requests

import rapidapi_reviews as base  # same folder: reuses is_generic, haversine_m, scrub_authors, HOST, BASE

SORTS = ["most_relevant", "newest", "highest_ranking", "lowest_ranking"]
KEY_PREFIX = "RAPIDAPI_KEY_"
NOT_KEYS = {"RAPIDAPI_KEY_ORDER", "RAPIDAPI_KEY_RESERVED"}


# --------------------------------------------------------------------------- keys
class KeyRejected(Exception):
    def __init__(self, label, status, msg):
        super().__init__(msg)
        self.label, self.status = label, status


def load_keys():
    """Return ({label: key}, [labels in priority order]) from the environment."""
    keys = {k[len(KEY_PREFIX):].upper(): v.strip() for k, v in os.environ.items()
            if k.startswith(KEY_PREFIX) and k not in NOT_KEYS and v.strip()}
    if not keys and os.environ.get("RAPIDAPI_KEY", "").strip():
        keys = {"DEFAULT": os.environ["RAPIDAPI_KEY"].strip()}
    order = [x.strip().upper() for x in os.environ.get("RAPIDAPI_KEY_ORDER", "").split(",") if x.strip()]
    labels = [x for x in order if x in keys] + sorted(x for x in keys if x not in order)
    return keys, labels


def load_reserved():
    """Labels in RAPIDAPI_KEY_RESERVED are never used by this script (kept for the Airflow ELT)."""
    return {x.strip().upper() for x in os.environ.get("RAPIDAPI_KEY_RESERVED", "").split(",") if x.strip()}


def parse_limits(headers):
    h = {k.lower(): v for k, v in headers.items()}

    def num(name):
        try:
            return int(h.get(name))
        except (TypeError, ValueError):
            return None

    return {"remaining": num("x-ratelimit-businesses-remaining"),
            "limit": num("x-ratelimit-businesses-limit"),
            "reset_s": num("x-ratelimit-businesses-reset")}


class KeyPool:
    """Bookkeeping in raw.api_key_usage on its own autocommit connection (survives rollbacks)."""

    def __init__(self, kconn, keys, labels, reserve=0):
        self.cur = kconn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)
        self.keys, self.labels = keys, labels
        self.usable = labels[: max(len(labels) - reserve, 0)] if reserve else list(labels)
        for label in labels:
            self.cur.execute("INSERT INTO raw.api_key_usage (key_label) VALUES (%s) ON CONFLICT DO NOTHING", (label,))

    def row(self, label):
        self.cur.execute("SELECT * FROM raw.api_key_usage WHERE key_label=%s", (label,))
        return self.cur.fetchone()

    def available(self, label):
        """Credits we believe this key still has (0 if exhausted or rejected)."""
        r = self.row(label)
        if r["status"] == "rejected":
            return 0
        if r["reset_at"] and r["reset_at"] <= datetime.now(timezone.utc):  # quota window passed: full again
            self.cur.execute("UPDATE raw.api_key_usage SET status='active', last_remaining=quota_limit, "
                             "reset_at=NULL, updated_at=now() WHERE key_label=%s", (label,))
            return r["quota_limit"]
        if r["status"] != "active":
            return 0
        return r["last_remaining"] if r["last_remaining"] is not None else r["quota_limit"]

    def pick(self, need):
        for label in self.usable:
            if self.available(label) >= need:
                return label
        return None

    def update(self, label, lim):
        reset_at = datetime.now(timezone.utc) + timedelta(seconds=lim["reset_s"]) if lim["reset_s"] else None
        status = "exhausted" if lim["remaining"] is not None and lim["remaining"] <= 0 else "active"
        self.cur.execute(
            """UPDATE raw.api_key_usage
               SET last_remaining = COALESCE(%s, last_remaining), quota_limit = COALESCE(%s, quota_limit),
                   reset_at = COALESCE(%s, reset_at), status = %s, last_used_at = now(), updated_at = now()
               WHERE key_label = %s""",
            (lim["remaining"], lim["limit"], reset_at, status, label))

    def add_spent(self, label, n):
        self.cur.execute("UPDATE raw.api_key_usage SET credits_spent_total = credits_spent_total + %s, "
                         "updated_at = now() WHERE key_label = %s", (n, label))

    def mark(self, label, status):
        self.cur.execute("UPDATE raw.api_key_usage SET status=%s, updated_at=now() WHERE key_label=%s",
                         (status, label))


def call(pool, label, endpoint, params):
    headers = {"x-rapidapi-key": pool.keys[label], "x-rapidapi-host": base.HOST}
    resp = requests.get(f"{base.BASE}/{endpoint}", headers=headers, params=params, timeout=60)
    lim = parse_limits(resp.headers)
    if resp.status_code in (401, 403):
        raise KeyRejected(label, "rejected", f"HTTP {resp.status_code} (key rejected / not subscribed)")
    if resp.status_code == 429:
        if lim["remaining"] is not None and lim["remaining"] > 0:  # per-second rate limit, not the monthly quota
            time.sleep(5)
            raise RuntimeError("HTTP 429 rate limit (quota not exhausted), will retry on the next run")
        raise KeyRejected(label, "exhausted", "HTTP 429 (monthly quota exhausted)")
    if not resp.ok:
        raise RuntimeError(f"HTTP {resp.status_code} on /{endpoint}: {resp.text[:300]}")
    pool.update(label, lim)
    return resp.json(), lim


def print_status(cur, labels_in_env, reserved=frozenset()):
    cur.execute("SELECT * FROM raw.api_key_usage ORDER BY key_label")
    rows = cur.fetchall()
    print(f"{'label':<12}{'status':<11}{'remaining':>10}{'spent':>8}  {'resets at (UTC)':<18}{'in .env':<9}reserved")
    for r in rows:
        reset = r["reset_at"].strftime("%Y-%m-%d %H:%M") if r["reset_at"] else "-"
        rem = "?" if r["last_remaining"] is None else r["last_remaining"]
        print(f"{r['key_label']:<12}{r['status']:<11}{rem!s:>10}{r['credits_spent_total']:>8}  {reset:<18} "
              f"{'yes' if r['key_label'] in labels_in_env else 'NO':<9}{'yes (Airflow)' if r['key_label'] in reserved else ''}")
    missing = [l for l in labels_in_env if l not in {r['key_label'] for r in rows}]
    if missing:
        print("In .env but never used yet:", ", ".join(missing))


# --------------------------------------------------------------------------- pulling
def log_raw(cur, place_id, endpoint, payload):
    cur.execute(
        "INSERT INTO raw.reviews_raw (source, source_ref, payload) VALUES (%s, %s, %s)",
        (f"rapidapi_local_business_data:{endpoint}", str(place_id), json.dumps(payload)),
    )


def record(cur, row, args, status, label=None, gstatus=None, returned=0, with_text=0, credits=0):
    cur.execute(
        """INSERT INTO raw.review_extra_plan
             (place_id, sort_by, source_kind, status, google_status, reviews_returned, with_text,
              credits_spent, key_label)
           VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s)
           ON CONFLICT (place_id, sort_by) DO NOTHING""",
        (row["place_id"], args.sort_by, args.source, status, gstatus, returned, with_text, credits, label),
    )


def pick_places(cur, args):
    if args.source == "known":
        cur.execute(
            """
            SELECT p.place_id, p.name, p.name_en, p.lat, p.lon, p.rapidapi_id, a.name_en AS area_name
            FROM core.places_dim p
            JOIN core.dim_areas a ON a.area_id = p.area_id
            WHERE p.rapidapi_id IS NOT NULL
              AND (EXISTS (SELECT 1 FROM raw.review_sample_plan s
                           WHERE s.place_id = p.place_id AND s.status = 'done')
                   OR EXISTS (SELECT 1 FROM raw.review_extra_plan x
                              WHERE x.place_id = p.place_id AND x.status = 'done'
                                AND x.sort_by <> %s))
              AND NOT EXISTS (SELECT 1 FROM raw.review_extra_plan e
                              WHERE e.place_id = p.place_id AND e.sort_by = %s)
            ORDER BY p.area_id, p.place_id
            """,
            (args.sort_by, args.sort_by),
        )
    else:
        # Coverage mode: ONE named place per H3 cell that has places but no reviews yet
        # (neither in reviews_fact nor pulled by this script), round-robin over areas.
        cur.execute(
            """
            WITH covered AS (
              SELECT q.h3_index FROM core.places_dim q JOIN core.reviews_fact r ON r.place_id = q.place_id
              UNION
              SELECT q.h3_index FROM core.places_dim q
              JOIN raw.review_extra_plan e ON e.place_id = q.place_id
              WHERE e.status = 'done' AND e.reviews_returned > 0
            ),
            cand AS (
              SELECT p.place_id, p.name, p.name_en, p.lat, p.lon, p.rapidapi_id, p.area_id, p.h3_index,
                     a.name_en AS area_name,
                     row_number() OVER (PARTITION BY p.h3_index ORDER BY p.place_id) AS rn_cell
              FROM core.places_dim p
              JOIN core.dim_areas a ON a.area_id = p.area_id
              WHERE p.duplicate_of IS NULL
                AND p.h3_index IS NOT NULL
                AND p.h3_index NOT IN (SELECT h3_index FROM covered WHERE h3_index IS NOT NULL)
                AND NULLIF(btrim(COALESCE(p.name_en, p.name)), '') IS NOT NULL
                AND p.place_id NOT IN (SELECT place_id FROM raw.review_sample_plan)
                AND p.place_id NOT IN (SELECT place_id FROM raw.review_extra_plan)
            ),
            one_per_cell AS (
              SELECT *, row_number() OVER (PARTITION BY area_id ORDER BY h3_index) AS rn
              FROM cand WHERE rn_cell = 1
            )
            SELECT place_id, name, name_en, lat, lon, rapidapi_id, area_name
            FROM one_per_cell
            ORDER BY rn, area_name
            """
        )
    return cur.fetchall()


def process(cur, row, args, pool, label):
    """Returns (credits_spent, message). Raises KeyRejected if the key is out of credits / rejected."""
    pid = row["place_id"]
    name = row["name_en"] or row["name"]
    area = row["area_name"].split("/")[0].strip()
    spent = 0
    business_id = row["rapidapi_id"]
    gstatus = None

    if args.source == "new":
        found, lim = call(pool, label, "search", {"query": f"{name} {area}", "limit": 1, "lat": row["lat"],
                                                  "lng": row["lon"], "zoom": 17, "region": "eg", "language": "en"})
        hits = found.get("data") or []
        spent += len(hits)
        pool.add_spent(label, len(hits))
        log_raw(cur, pid, "search", found)
        cur.connection.commit()  # keep the search response even if the reviews call fails
        if not hits:
            record(cur, row, args, "not_found", label)
            return spent, "not_found"
        hit = hits[0]
        dist = base.haversine_m(row["lat"], row["lon"], hit.get("latitude", 0), hit.get("longitude", 0))
        gstatus = hit.get("business_status")
        if dist > base.MAX_MATCH_DISTANCE_M:
            record(cur, row, args, "not_found", label, gstatus)
            return spent, f"not_found (match {dist:.0f} m away)"
        business_id = hit.get("business_id")
        cur.execute("UPDATE core.places_dim SET rapidapi_id=%s WHERE place_id=%s", (business_id, pid))
        if gstatus and gstatus.startswith("CLOSED"):
            record(cur, row, args, "closed", label, gstatus)
            return spent, f"closed ({gstatus})"

    revs, lim = call(pool, label, base.REVIEWS_ENDPOINT, {"business_id": business_id, "limit": args.limit,
                                                          "sort_by": args.sort_by, "region": "eg"})
    data = revs.get("data") or {}
    reviews = data.get("reviews", []) if isinstance(data, dict) else data
    n = len(reviews)
    with_text = sum(1 for r in reviews if (r.get("review_text") or "").strip())
    stars = Counter(r.get("rating") for r in reviews)
    pool.add_spent(label, n)
    # Non-default sorts are tagged in raw.reviews_raw.source so the load can mark them (sql/20_pull_sort.sql).
    tag = "business-reviews" if args.sort_by == "newest" else f"business-reviews:{args.sort_by}"
    log_raw(cur, pid, tag, base.scrub_authors(revs))
    spent += n
    record(cur, row, args, "done", label, gstatus, n, with_text, spent)
    extra = f" | remaining on {label}: {lim['remaining']}" if args.show_limits else ""
    return spent, f"done ({n} reviews, {with_text} with text, stars {dict(sorted(stars.items()))}){extra}"


def connect():
    return psycopg2.connect(
        host=os.environ["POSTGRES_HOST"], port=os.environ.get("POSTGRES_PORT", "5432"),
        dbname=os.environ["POSTGRES_DB"], user=os.environ["POSTGRES_USER"],
        password=os.environ["POSTGRES_PASSWORD"], sslmode="require",
    )


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--source", choices=["known", "new"])
    ap.add_argument("--sort-by", choices=SORTS, default="newest",
                    help="default newest (unbiased). lowest_ranking is biased and was stopped on 2026-12-04")
    ap.add_argument("--limit", type=int, default=10, help="reviews per place (= credits per place)")
    ap.add_argument("--max-credits", type=int, default=100, help="budget for this run, across all keys")
    ap.add_argument("--max-places", type=int, default=0, help="0 = no limit")
    ap.add_argument("--reserve-keys", type=int, default=0,
                    help="never use the last N keys of the order (kept for the future Airflow ELT)")
    ap.add_argument("--allow-repeat", action="store_true",
                    help="allow --source known with --sort-by newest (re-pulls reviews already stored, wastes credits)")
    ap.add_argument("--show-limits", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--status", action="store_true", help="print the key pool and exit")
    ap.add_argument("--set-remaining", nargs=2, metavar=("LABEL", "N"),
                    help="seed/correct a key's remaining credits (use --reset-days for its quota reset)")
    ap.add_argument("--reset-days", type=float, default=None)
    ap.add_argument("--reactivate", metavar="LABEL", help="mark a rejected/exhausted key active again")
    args = ap.parse_args()

    if args.source == "known" and args.sort_by == "newest" and not args.allow_repeat:
        sys.exit("Refusing: --source known --sort-by newest would re-pull the newest reviews already stored "
                 "(you pay credits for duplicates). Use --source new for coverage, or pass --allow-repeat if you really mean it.")

    missing = [k for k in ("POSTGRES_HOST", "POSTGRES_DB", "POSTGRES_USER", "POSTGRES_PASSWORD")
               if not os.environ.get(k)]
    if missing:
        sys.exit(f"Missing in .env: {', '.join(missing)}")
    keys, labels = load_keys()

    kconn = connect()
    kconn.autocommit = True
    kcur = kconn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)

    # ---- key admin commands (no API calls, no credits)
    if args.set_remaining:
        label, n = args.set_remaining[0].upper(), int(args.set_remaining[1])
        reset = (datetime.now(timezone.utc) + timedelta(days=args.reset_days)) if args.reset_days else None
        kcur.execute(
            """INSERT INTO raw.api_key_usage (key_label, last_remaining, reset_at, status)
               VALUES (%s, %s, %s, %s)
               ON CONFLICT (key_label) DO UPDATE SET last_remaining = EXCLUDED.last_remaining,
                 reset_at = COALESCE(EXCLUDED.reset_at, raw.api_key_usage.reset_at),
                 status = EXCLUDED.status, updated_at = now()""",
            (label, n, reset, "active" if n > 0 else "exhausted"))
    if args.reactivate:
        kcur.execute("UPDATE raw.api_key_usage SET status='active', updated_at=now() WHERE key_label=%s",
                     (args.reactivate.upper(),))
    if args.status or args.set_remaining or args.reactivate:
        print_status(kcur, labels, load_reserved())
        return
    if not args.source:
        sys.exit("--source known|new is required for a pull")
    if not keys:
        sys.exit("No keys found: set RAPIDAPI_KEY_<LABEL>=... in .env (see the docstring)")

    pool = KeyPool(kconn, keys, labels, args.reserve_keys)
    reserved = load_reserved()
    pool.usable = [x for x in pool.usable if x not in reserved]
    conn = connect()
    conn.autocommit = False
    cur = conn.cursor(cursor_factory=psycopg2.extras.RealDictCursor)

    rows = pick_places(cur, args)
    per_place = args.limit + (1 if args.source == "new" else 0)
    print(f"{len(rows)} candidate places | {per_place} credits/place worst case | "
          f"sort_by={args.sort_by} | budget {args.max_credits} | keys: {', '.join(pool.usable) or 'none'}")

    if args.dry_run:
        first = pool.pick(per_place)
        print(f"first key that would be used: {first or 'NONE with enough credits'}")
        for r in rows[: args.max_places or 40]:
            nm = r["name_en"] or r["name"]
            flag = "  [skip: generic name]" if base.is_generic(nm) else ""
            print(f"  would query: {nm} | {r['area_name']}{flag}")
        return

    total, done, stop = 0, 0, False
    for r in rows:
        if stop or (args.max_places and done >= args.max_places):
            break
        nm = r["name_en"] or r["name"]
        if args.source == "new" and base.is_generic(nm):
            record(cur, r, args, "skipped")
            conn.commit()
            print(f"  {nm}: skipped (generic name) | credits 0")
            continue
        if total + per_place > args.max_credits:
            print(f"Stopping: next place could exceed --max-credits ({args.max_credits}).")
            break
        while True:  # retry the same place with the next key if this one runs out
            label = pool.pick(per_place)
            if not label:
                print("Stopping: no key with enough credits left (see --status).")
                stop = True
                break
            try:
                spent, msg = process(cur, r, args, pool, label)
                conn.commit()
            except KeyRejected as e:
                conn.rollback()
                pool.mark(e.label, e.status)
                print(f"  key {e.label}: {e} -> marked {e.status}, trying the next key")
                continue
            except Exception as e:  # place stays retryable (no plan row written)
                conn.rollback()
                print(f"  ERROR {r['place_id']} ({nm}) [{label}]: {e}")
                break
            total += spent
            done += 1
            print(f"  [{label}] {nm}: {msg} | credits {spent} | total {total}")
            time.sleep(1)
            break

    print(f"Finished. Places processed: {done} | credits spent this run: {total}")
    print_status(kcur, labels, reserved)
    print("Next: run sql/transforms/20_load_reviews_fact.sql (the version with pull_sort) to load the new reviews into core.reviews_fact.")


if __name__ == "__main__":
    main()
