"""Weekly ELT for the gmaps pipeline.

quality_checks_before -> key_status -> pull_reviews -> quality_checks_after

Safety defaults (so a wrong run cannot hurt the data or burn the team's credits):
- paused on creation, one run at a time, no catch-up, no retries
- connects through the `gmaps_db` connection (restricted airflow_etl role)
- pull_reviews is a DRY RUN unless a person triggers the DAG manually with dry_run = false;
  scheduled runs are always dry runs
- hard caps in code (HARD_CAP_*) apply even if someone types bigger numbers in the trigger form
- only the RapidAPI key reserved for Airflow may exist in this container (airflow/.env)
- the pull only lands raw payloads (raw.reviews_raw); loading into core.reviews_fact is a later task
"""
from __future__ import annotations

import os
import subprocess
import sys
from datetime import datetime
from pathlib import Path

from airflow.decorators import dag, task
from airflow.exceptions import AirflowFailException
from airflow.hooks.base import BaseHook
from airflow.models.param import Param
from airflow.operators.python import get_current_context
from airflow.providers.postgres.hooks.postgres import PostgresHook

CONN_ID = "gmaps_db"
SQL_DIR = Path("/opt/airflow/sql")
INGESTION_DIR = Path("/opt/airflow/ingestion")
QUALITY_SQL = "25_quality_checks_pipeline.sql"  # rows shaped (check_name, violations, status)
PULL_SCRIPT = INGESTION_DIR / "rapidapi_reviews_extra.py"

# No run may ever exceed these, whatever the trigger form says.
HARD_CAP_CREDITS = 100
HARD_CAP_LIMIT = 50  # reviews per place (= credits per place)
HARD_CAP_PLACES = 50

NOT_KEY_VARS = {"RAPIDAPI_KEY_ORDER", "RAPIDAPI_KEY_RESERVED"}


def _run_quality_gate() -> int:
    sql = (SQL_DIR / QUALITY_SQL).read_text(encoding="utf-8")
    rows = PostgresHook(postgres_conn_id=CONN_ID).get_records(sql)

    failed = []
    for check_name, violations, status in rows:
        if status == "FAIL":
            failed.append((check_name, violations))
        print(f"{status:5} {violations!s:>6}  {check_name}")

    if failed:
        raise AirflowFailException(f"{len(failed)} quality check(s) failed: {failed}")
    return len(rows)


def _script_env() -> dict:
    """Environment for the ingestion script: POSTGRES_* come from the gmaps_db connection,
    so the script runs as airflow_etl and never as an admin role."""
    labels = [k for k in os.environ if k.startswith("RAPIDAPI_KEY_") and k not in NOT_KEY_VARS]
    if len(labels) != 1:
        raise AirflowFailException(
            "airflow/.env must hold exactly ONE RapidAPI key (the one reserved for Airflow); "
            f"found {len(labels)}. Never put the other team members' keys here."
        )
    c = BaseHook.get_connection(CONN_ID)
    env = dict(os.environ)
    env.update(
        POSTGRES_HOST=c.host,
        POSTGRES_PORT=str(c.port or 5432),
        POSTGRES_DB=c.schema,
        POSTGRES_USER=c.login,
        POSTGRES_PASSWORD=c.password,
    )
    return env


def _run_script(args: list[str], timeout: int = 1800) -> None:
    print("running rapidapi_reviews_extra.py", " ".join(args))
    res = subprocess.run(
        [sys.executable, str(PULL_SCRIPT), *args],
        env=_script_env(),
        cwd=str(INGESTION_DIR),
        capture_output=True,
        text=True,
        timeout=timeout,
    )
    if res.stdout:
        print(res.stdout)
    if res.stderr:
        print(res.stderr)
    if res.returncode != 0:
        raise AirflowFailException(f"rapidapi_reviews_extra.py exited with code {res.returncode}")


@dag(
    dag_id="gmaps_weekly_elt",
    schedule="@weekly",
    start_date=datetime(2026, 12, 1),
    catchup=False,
    max_active_runs=1,
    is_paused_upon_creation=True,
    default_args={"retries": 0},
    params={
        "dry_run": Param(True, type="boolean", description="Keep true to only plan. Scheduled runs are always dry runs."),
        "source": Param("new", type="string", enum=["new", "known"], description="new = places not pulled yet."),
        "limit": Param(10, type="integer", minimum=1, maximum=HARD_CAP_LIMIT, description="Reviews per place (= credits per place)."),
        "max_places": Param(5, type="integer", minimum=1, maximum=HARD_CAP_PLACES),
        "max_credits": Param(20, type="integer", minimum=1, maximum=HARD_CAP_CREDITS, description="Budget for this run."),
    },
    tags=["gmaps"],
)
def gmaps_weekly_elt():
    @task
    def quality_checks() -> int:
        return _run_quality_gate()

    @task
    def key_status() -> None:
        _run_script(["--status"], timeout=300)

    @task
    def pull_reviews() -> None:
        ctx = get_current_context()
        p = ctx["params"]
        manual = ctx["dag_run"].run_type == "manual"
        dry_run = bool(p["dry_run"]) or not manual  # scheduled runs never spend credits

        max_credits = min(int(p["max_credits"]), HARD_CAP_CREDITS)
        limit = min(int(p["limit"]), HARD_CAP_LIMIT)
        max_places = min(int(p["max_places"]), HARD_CAP_PLACES)

        args = [
            "--source", str(p["source"]),
            "--sort-by", "newest",  # unbiased order; never lowest_ranking
            "--limit", str(limit),
            "--max-places", str(max_places),
            "--max-credits", str(max_credits),
            "--reserve-keys", "0",  # the only key in this container is the one reserved for Airflow
        ]
        if dry_run:
            args.append("--dry-run")
        # --allow-repeat is never passed: it re-pulls stored reviews and wastes credits.
        print(f"dry_run={dry_run} manual={manual} max_credits={max_credits} limit={limit} max_places={max_places}")
        _run_script(args)

    (
        quality_checks.override(task_id="quality_checks_before")()
        >> key_status()
        >> pull_reviews()
        >> quality_checks.override(task_id="quality_checks_after")()
    )


gmaps_weekly_elt()
