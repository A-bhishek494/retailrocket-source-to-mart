#!/usr/bin/env bash
# =====================================================================
# run_pipeline.sh
# One-shot: creates DB (if needed), loads the 4 Retailrocket CSVs,
# runs staging -> mart -> validation, and writes validation output to
# a timestamped log file you can paste into docs/source_inspection.md.
#
# Usage:
#   ./run_pipeline.sh /path/to/csv/folder [database_name]
#
# Requires: psql on PATH, a running PostgreSQL server you can connect
# to (adjust PGHOST/PGUSER/PGPASSWORD env vars as needed for your setup).
# =====================================================================
set -euo pipefail

DATA_DIR="${1:?Usage: ./run_pipeline.sh /path/to/csv/folder [database_name]}"
DB_NAME="${2:-retailrocket_mart}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SQL_DIR="${SCRIPT_DIR}/sql"
LOG_FILE="${SCRIPT_DIR}/validation_output_$(date +%Y%m%d_%H%M%S).txt"

for f in events.csv item_properties_part1.csv item_properties_part2.csv category_tree.csv; do
  if [ ! -f "${DATA_DIR}/${f}" ]; then
    echo "ERROR: expected file not found: ${DATA_DIR}/${f}"
    exit 1
  fi
done

echo "== Creating database (if it doesn't exist) =="
createdb "${DB_NAME}" 2>/dev/null || echo "  (database ${DB_NAME} already exists, continuing)"

echo "== 1/4: Creating schemas + raw tables =="
psql -d "${DB_NAME}" -f "${SQL_DIR}/source_to_mart_analytics_design.sql"

echo "== Loading raw CSVs =="
psql -d "${DB_NAME}" -c "\copy raw.events FROM '${DATA_DIR}/events.csv' WITH (FORMAT csv, HEADER true);"
psql -d "${DB_NAME}" -c "\copy raw.item_properties FROM '${DATA_DIR}/item_properties_part1.csv' WITH (FORMAT csv, HEADER true);"
psql -d "${DB_NAME}" -c "\copy raw.item_properties FROM '${DATA_DIR}/item_properties_part2.csv' WITH (FORMAT csv, HEADER true);"
psql -d "${DB_NAME}" -c "\copy raw.category_tree FROM '${DATA_DIR}/category_tree.csv' WITH (FORMAT csv, HEADER true);"

echo "== 2/4: Running staging transformations =="
psql -d "${DB_NAME}" -f "${SQL_DIR}/staging_transformations.sql"

echo "== 3/4: Running mart transformations =="
psql -d "${DB_NAME}" -f "${SQL_DIR}/mart_transformations.sql"

echo "== 4/4: Running validation checks (output -> ${LOG_FILE}) =="
psql -d "${DB_NAME}" -f "${SQL_DIR}/validation_checks.sql" > "${LOG_FILE}" 2>&1

if grep -qi "ERROR" "${LOG_FILE}"; then
  echo "!! Validation run completed but errors were found in ${LOG_FILE} -- review before trusting the mart."
  grep -i "ERROR" "${LOG_FILE}"
  exit 1
fi

echo ""
echo "== Done. Pipeline built successfully. =="
echo "Validation output written to: ${LOG_FILE}"
echo "Next: paste the relevant sections of that file into docs/source_inspection.md"
echo "      (replacing each [[RUN: ...]] marker) and into docs/architecture_note.md"
echo "      where evidence is referenced."
