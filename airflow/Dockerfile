# Pinned Airflow 2.x image (official image already ships the Postgres provider).
# Check the tag exists on Docker Hub before building; bump deliberately, not by accident.
FROM apache/airflow:2.10.5

COPY requirements.txt /requirements.txt
RUN pip install --no-cache-dir -r /requirements.txt
