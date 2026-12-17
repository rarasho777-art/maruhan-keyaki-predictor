#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TARGET_DATE="${1:-$(TZ=Asia/Tokyo date +%Y-%m-%d)}"

if [ "${SKIP_CLOUD_SYNC:-0}" != "1" ] && [ -f "${ROOT}/scripts/sync_with_cloud.rb" ]; then
  echo "[0/8] Pulling & merging latest cloud data (GitHub/Cloudflare Pages -> Local)..."
  ruby "${ROOT}/scripts/sync_with_cloud.rb" pull --soft
fi

echo "[1/8] Importing min-repo hall history into SQLite..."
if [ -f "${ROOT}/data/minrepo_latest.html" ]; then
  ruby "${ROOT}/scripts/fetch_minrepo.rb" "${ROOT}/data/minrepo_latest.html"
fi

echo "[2/8] Importing X hints (@bugten_maruhan / @nasp_kyk) & LINE history (if present)..."
if [ -f "${ROOT}/data/x_posts_input.json" ]; then
  ruby "${ROOT}/scripts/x_hints.rb" "${ROOT}/data/x_posts_input.json"
fi
if [ -f "${ROOT}/data/line_history.txt" ]; then
  ruby "${ROOT}/scripts/import_line.rb" "${ROOT}/data/line_history.txt"
fi

echo "[3/8] Importing per-unit data (per-machine calibrated koyaku models)..."
if [ -f "${ROOT}/data/unit_data_input.json" ]; then
  ruby "${ROOT}/scripts/import_units.rb" "${ROOT}/data/unit_data_input.json"
fi

echo "[4/8] Running hall & focus-machine (ハナハナ/ジャグラー) analysis for ${TARGET_DATE}..."
ruby "${ROOT}/scripts/analyze_predict.rb" "${TARGET_DATE}"

echo "[5/8] Computing GO/PLAY/CAUTION/SKIP day expectation & 7-day forecast..."
ruby "${ROOT}/scripts/day_expectation.rb" "${TARGET_DATE}"

echo "[6/8] Running pure data-driven walk-forward learning & unit-number predictions..."
ruby "${ROOT}/scripts/unit_learn_predict.rb" "${TARGET_DATE}"

echo "[7/8] Building Web dashboard, history archive & preparing Google Sheets batch..."
ruby "${ROOT}/scripts/build_dashboard.rb"
ruby "${ROOT}/scripts/build_history_page.rb"
ruby "${ROOT}/scripts/prepare_sheets_batch.rb"

if [ "${SKIP_CLOUD_SYNC:-0}" != "1" ] && [ -f "${ROOT}/scripts/sync_with_cloud.rb" ]; then
  echo "[8/8] Pushing merged data & dashboard to GitHub -> Cloudflare Pages..."
  ruby "${ROOT}/scripts/sync_with_cloud.rb" push --soft
fi

echo "Done! Dashboard: ${ROOT}/web/index.html"
