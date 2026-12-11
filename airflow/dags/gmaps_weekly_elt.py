"""Weekly ELT for the gmaps pipeline (MVP: quality gate only).

Safety defaults:
- paused on creation, one run at a time, no catch-up, no retries
- connects through the `gmaps_db` connection (restricted airflow_etl role)
- later tasks (OSM refresh, RapidAPI pull with a credit cap, load/transform)
  are added AFTER the quality gate has been proven here.
"""
from __future__ import annotations

from datetime import datetime
from pathlib import Path

from airflow.decorators import dag, task
from airflow.exceptions import AirflowFailException
from airflow.providers.postgres.hooks.postgres import PostgresHook

CONN_ID = "gmaps_db"
SQL_DIR = Path("/opt/airflow/sql")
# Must return rows shaped (check_name, violations, status); status 'FAIL' fails the run.
QUALITY_SQL = "25_quality_checks_pipeline.sql"


@dag(
    dag_id="gmaps_weekly_elt",
    schedule="@weekly",
    start_date=datetime(2026, 12, 1),
    catchup=False,
    max_active_runs=1,
    is_paused_upon_creation=True,
    default_args={"retries": 0},
    tags=["gmaps"],
)
def gmaps_weekly_elt():
    @task
    def quality_checks() -> int:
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

    quality_checks()


gmaps_weekly_elt()
