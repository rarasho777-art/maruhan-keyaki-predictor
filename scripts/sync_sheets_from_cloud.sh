#!/bin/bash
set -euo pipefail

# クラウド（GitHub/Cloudflare Pages）の最新データを取得してローカル＆Googleスプレッドシートを一括同期するスクリプト
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SPREADSHEET_ID="${SPREADSHEET_ID:-$(ruby -rjson -e 'puts(JSON.parse(File.read(ARGV[0]))["spreadsheet_id"].to_s)' "${ROOT}/config.json")}"

echo "[1/3] Pulling latest data from GitHub (Single Source of Truth)..."
ruby "${ROOT}/scripts/sync_with_cloud.rb" pull --force

echo "[2/3] Generating Google Sheets batch JSON from latest cloud DB..."
ruby "${ROOT}/scripts/prepare_sheets_batch.rb"

if [ -z "${SPREADSHEET_ID}" ]; then
  echo "[3/3] config.json の spreadsheet_id が未設定のため Google Sheets 同期をスキップしました。"
  exit 0
fi

echo "[3/3] Updating Google Sheets (${SPREADSHEET_ID})..."
if command -v gsheets >/dev/null 2>&1; then
  gsheets mutate batch "${SPREADSHEET_ID}" -f "${ROOT}/data/sheets_batch.json"
else
  echo "※ gsheets CLI が現在のPATHに見つかりません:"
  echo "  gsheets mutate batch ${SPREADSHEET_ID} -f ${ROOT}/data/sheets_batch.json"
fi

echo "Done! Local & Google Sheets are now synced with Cloudflare Pages/GitHub."
