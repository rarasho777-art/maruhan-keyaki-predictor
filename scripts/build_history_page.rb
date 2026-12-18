#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
ARCHIVE_PATH = File.join(ROOT, "data", "history_archive.json")
CONFIG_PATH = File.join(ROOT, "config.json")
WEB_DIR = File.join(ROOT, "web")
FileUtils.mkdir_p(WEB_DIR)

unless File.exist?(ARCHIVE_PATH)
  warn "Archive JSON not found: #{ARCHIVE_PATH} (run unit_learn_predict.rb first)"
  exit 1
end

config = File.exist?(CONFIG_PATH) ? JSON.parse(File.read(CONFIG_PATH, encoding: "UTF-8")) : {}
archive = JSON.parse(File.read(ARCHIVE_PATH, encoding: "UTF-8"))

STORE_NAME = archive["store_name"] || config["store_name"] || "マルハン水戸けやき台店"
STORE_SHORT = archive["store_short_name"] || config["store_short_name"] || STORE_NAME
ERA_START = archive["era_start_date"] || config["era_start_date"] || "2025-12-01"
ERA_SHORT = ERA_START[5, 5].tr("-", "/").sub(/\A0/, "").gsub("/0", "/")

embedded_json = JSON.generate(archive).gsub("</", "<\\/")

html = <<~HTML
<!DOCTYPE html>
<html lang="ja">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<meta name="robots" content="noindex, nofollow">
<meta name="theme-color" content="#090e1a">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent">
<meta name="apple-mobile-web-app-title" content="#{STORE_SHORT} 検証ログ">
<link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><rect width=%22100%22 height=%22100%22 rx=%2222%22 fill=%22%230f172a%22/><text x=%2250%22 y=%2268%22 font-size=%2258%22 text-anchor=%22middle%22>📜</text></svg>">
<title>過去予想＆検証アーカイブ | #{STORE_NAME}（#{ERA_SHORT}〜）</title>
<style>
  :root {
    --bg: #090e1a;
    --surface: #111827;
    --surface-2: #1e293b;
    --border: rgba(148, 163, 184, 0.16);
    --text: #f8fafc;
    --muted: #94a3b8;
    --accent: #38bdf8;
    --gold: #f59e0b;
    --emerald: #10b981;
    --rose: #f43f5e;
    --violet: #a78bfa;
  }
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body {
    font-family: -apple-system, BlinkMacSystemFont, "Hiragino Sans", "Hiragino Kaku Gothic ProN", "Yu Gothic", sans-serif;
    background: radial-gradient(circle at top right, #172554 0%, var(--bg) 42%);
    color: var(--text);
    line-height: 1.55;
    min-height: 100vh;
    padding: 20px 14px 56px;
  }
  .container { max-width: 1280px; margin: 0 auto; }
  header {
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: flex-end;
    gap: 12px; margin-bottom: 18px; padding-bottom: 14px;
    border-bottom: 1px solid var(--border);
  }
  h1 { font-size: clamp(1.18rem, 2.3vw, 1.65rem); font-weight: 800; display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }
  .meta { font-size: 0.8rem; color: var(--muted); margin-top: 5px; }
  .btn {
    display: inline-flex; align-items: center; gap: 6px;
    padding: 9px 14px; border-radius: 10px; font-size: 0.83rem; font-weight: 700;
    text-decoration: none; color: var(--text); background: var(--surface-2);
    border: 1px solid var(--border); cursor: pointer;
  }
  .btn-primary { background: linear-gradient(135deg, #0284c7, #2563eb); border-color: transparent; }
  .btn:hover { border-color: var(--accent); }
  .pill {
    display: inline-flex; align-items: center; padding: 3px 9px; border-radius: 999px;
    font-size: 0.72rem; font-weight: 700; background: rgba(56,189,248,0.16); color: var(--accent);
    border: 1px solid rgba(56,189,248,0.32);
  }
  .card {
    background: rgba(17, 24, 39, 0.9); border: 1px solid var(--border);
    border-radius: 16px; padding: 18px; margin-bottom: 18px; min-width: 0;
  }
  .card h2 {
    font-size: 1rem; font-weight: 800; margin-bottom: 12px;
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px;
  }
  .sum-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(260px, 1fr)); gap: 12px; margin-bottom: 18px; }
  .sum-card {
    background: rgba(30, 41, 59, 0.65); border: 1px solid var(--border);
    border-radius: 14px; padding: 14px 16px;
  }
  .sum-title { font-size: 0.9rem; font-weight: 800; margin-bottom: 8px; display: flex; justify-content: space-between; gap: 6px; align-items: center; }
  .kpi-row { display: grid; grid-template-columns: repeat(3, 1fr); gap: 8px; margin-top: 6px; }
  .kpi { background: rgba(15, 23, 42, 0.8); border-radius: 9px; padding: 8px 6px; text-align: center; }
  .kpi-lbl { font-size: 0.68rem; color: var(--muted); }
  .kpi-val { font-size: 0.96rem; font-weight: 900; margin-top: 2px; }
  .pos { color: #34d399; font-weight: 800; }
  .neg { color: #fb7185; font-weight: 800; }
  .muted { color: var(--muted); }

  .controls {
    display: flex; flex-wrap: wrap; gap: 8px; align-items: center; margin-bottom: 14px;
  }
  select.date-sel {
    padding: 9px 12px; border-radius: 10px; font-size: 0.88rem; font-weight: 700;
    background: #0f172a; color: var(--text); border: 1px solid rgba(56,189,248,0.4);
  }
  .tabs { display: flex; flex-wrap: wrap; gap: 7px; }
  .tab-btn {
    padding: 7px 12px; border-radius: 9px; font-size: 0.78rem; font-weight: 700;
    background: var(--surface-2); color: var(--muted); border: 1px solid var(--border); cursor: pointer;
  }
  .tab-btn.active { background: rgba(245,158,11,0.22); color: #fff; border-color: var(--gold); }

  .day-box {
    background: rgba(15, 23, 42, 0.72); border: 1px solid var(--border);
    border-radius: 14px; padding: 14px; margin-bottom: 14px;
  }
  .day-head {
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px;
    padding-bottom: 10px; margin-bottom: 10px; border-bottom: 1px solid var(--border);
  }
  .day-title { font-size: 0.96rem; font-weight: 800; }
  .pick-list { display: grid; grid-template-columns: repeat(auto-fit, minmax(300px, 1fr)); gap: 10px; }
  .pick-item {
    background: rgba(30, 41, 59, 0.62); border: 1px solid var(--border);
    border-radius: 11px; padding: 11px 12px;
  }
  .pick-item.hit-high { border-color: rgba(245,158,11,0.7); background: rgba(245,158,11,0.09); }
  .pick-item.hit-win { border-color: rgba(16,185,129,0.55); background: rgba(16,185,129,0.07); }
  .pick-top { display: flex; justify-content: space-between; align-items: center; gap: 8px; margin-bottom: 6px; }
  .pick-unit { font-size: 1.06rem; font-weight: 900; }
  .badge { display: inline-block; font-size: 0.7rem; font-weight: 800; padding: 2px 7px; border-radius: 6px; }
  .b-high { background: rgba(245,158,11,0.24); color: #fde68a; border: 1px solid rgba(245,158,11,0.5); }
  .b-win { background: rgba(16,185,129,0.22); color: #6ee7b7; border: 1px solid rgba(16,185,129,0.45); }
  .b-hv { background: rgba(167,139,250,0.22); color: #ddd6fe; border: 1px solid rgba(167,139,250,0.45); }
  .b-loss { background: rgba(244,63,94,0.18); color: #fda4af; border: 1px solid rgba(244,63,94,0.38); }
  .pick-actual { font-size: 0.82rem; margin-bottom: 5px; }
  .pick-reasons { font-size: 0.74rem; color: #cbd5e1; line-height: 1.45; }
  .prob-grid { display: grid; grid-template-columns: repeat(4, 1fr); gap: 5px; margin: 6px 0; }
  .prob-cell {
    background: rgba(15, 23, 42, 0.75); border: 1px solid var(--border);
    border-radius: 7px; padding: 4px 5px; text-align: center;
  }
  .prob-cell.rb-hi { border-color: rgba(245, 158, 11, 0.65); background: rgba(245, 158, 11, 0.12); }
  .prob-cell.k-hi { border-color: rgba(167, 139, 250, 0.65); background: rgba(167, 139, 250, 0.12); }
  .prob-lbl { font-size: 0.63rem; color: var(--muted); }
  .prob-val { font-size: 0.78rem; font-weight: 800; color: #f8fafc; }
  .mini-chart-wrap {
    margin: 6px 0; padding: 5px 7px; border-radius: 8px;
    background: rgba(15, 23, 42, 0.65); border: 1px solid var(--border);
  }
  .mini-chart-hdr { display: flex; justify-content: space-between; font-size: 0.66rem; color: var(--muted); margin-bottom: 2px; }
  .top10-box {
    margin-top: 12px; padding-top: 10px; border-top: 1px dashed var(--border);
  }
  .top10-head {
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px; margin-bottom: 8px;
  }
  .sub-tab-btn {
    padding: 5px 10px; border-radius: 8px; font-size: 0.74rem; font-weight: 700;
    background: var(--surface-2); color: var(--muted); border: 1px solid var(--border); cursor: pointer;
  }
  .sub-tab-btn.active { background: rgba(56, 189, 248, 0.22); color: #fff; border-color: var(--accent); }
  .pick-badge-mini {
    display: inline-block; padding: 1px 6px; border-radius: 5px; font-size: 0.68rem; font-weight: 800;
    background: rgba(245, 158, 11, 0.22); color: #fde68a; border: 1px solid rgba(245, 158, 11, 0.45);
  }

  .chart-wrap { width: 100%; overflow-x: auto; -webkit-overflow-scrolling: touch; }
  .legend { display: flex; flex-wrap: wrap; gap: 10px 14px; font-size: 0.76rem; margin-bottom: 8px; }
  .leg-dot { display: inline-block; width: 10px; height: 10px; border-radius: 50%; margin-right: 5px; }

  .table-wrap { max-height: 420px; overflow: auto; -webkit-overflow-scrolling: touch; border-radius: 10px; }
  table { width: 100%; min-width: 520px; border-collapse: collapse; font-size: 0.8rem; }
  th, td { padding: 8px 7px; border-bottom: 1px solid var(--border); text-align: left; }
  th { color: var(--muted); font-size: 0.74rem; position: sticky; top: 0; background: var(--surface); }
  tbody tr { cursor: pointer; }
  tbody tr:hover { background: rgba(56, 189, 248, 0.1); }
  tbody tr.active-row { background: rgba(245, 158, 11, 0.14); }

  button, .btn, .tab-btn, .sub-tab-btn, select, tbody tr[data-jump-date] {
    touch-action: manipulation;
    -webkit-tap-highlight-color: rgba(56, 189, 248, 0.25);
  }
  .btn:active, .tab-btn:active, .sub-tab-btn:active {
    transform: scale(0.97);
    opacity: 0.9;
  }
  .period-bar {
    display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between;
    gap: 10px; padding: 12px 15px; border-radius: 14px; margin-bottom: 16px;
    background: rgba(15, 23, 42, 0.88); border: 1px solid rgba(56, 189, 248, 0.35);
  }
  .period-bar-left { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }
  .status-box {
    padding: 12px 14px; border-radius: 11px; font-size: 0.84rem; font-weight: 700;
    background: rgba(14, 165, 233, 0.14); border: 1px solid rgba(56, 189, 248, 0.45); color: #e0f2fe;
  }
  .status-box.err {
    background: rgba(244, 63, 94, 0.16); border-color: rgba(244, 63, 94, 0.55); color: #fecdd3;
  }

  @media (max-width: 640px) {
    body { padding: 14px 10px 44px; }
    .card { padding: 14px 12px; }
    .pick-list { grid-template-columns: 1fr; }
    .prob-grid { grid-template-columns: repeat(2, 1fr); }
    select, input { font-size: 16px !important; }
  }
</style>
</head>
<body>
<div class="container">
  <header>
    <div>
      <h1>📜 #{STORE_NAME} 過去予想＆検証アーカイブ <span class="pill">#{ERA_SHORT}〜1年分全日収録</span></h1>
      <div class="meta" id="meta-info"></div>
    </div>
    <div style="display:flex;gap:8px;flex-wrap:wrap;">
      <a class="btn btn-primary" href="/">← 本日の予想へ戻る</a>
    </div>
  </header>

  <section class="period-bar">
    <div class="period-bar-left">
      <span style="font-size:0.84rem;font-weight:800;color:#e0f2fe;">🗓️ 表示期間・月切替：</span>
      <select class="date-sel" id="period-select" aria-label="表示期間または月を選択"></select>
      <span class="pill" id="period-days-pill"></span>
    </div>
    <div style="font-size:0.74rem;color:var(--muted);">月を切り替えると過去1年分（2025-12〜）の全機種・全台詳細を自動読み込みします</div>
  </section>

  <section class="sum-grid" id="summary-grid"></section>

  <section class="card">
    <h2>
      <span>📈 累積エッジ推移（予想TOP3平均 − 当日機種平均）</span>
      <span style="font-size:0.75rem;color:var(--muted);" id="chart-period-label">右肩上がり＝機種平均を上回り続けている状態</span>
    </h2>
    <div class="legend" id="chart-legend"></div>
    <div class="chart-wrap" id="chart-box"></div>
  </section>

  <section class="card" id="detail-section">
    <h2>
      <span>🔍 日別・当時の予想 vs 実際の結果（答え合わせ詳細）</span>
      <span style="font-size:0.75rem;color:var(--muted);">すべて当日データを見ずに前日以前のみで出した予想です</span>
    </h2>
    <div class="controls">
      <button type="button" class="btn" id="btn-prev-day">◀ 古い日</button>
      <select class="date-sel" id="date-select" aria-label="日付を選択"></select>
      <button type="button" class="btn" id="btn-next-day">新しい日 ▶</button>
      <div class="tabs" id="machine-filter"></div>
    </div>
    <div id="day-detail-container"></div>
  </section>

  <section class="card">
    <h2>
      <span>📋 検証ログ一覧（タップすると上の詳細へ移動）</span>
      <span style="font-size:0.75rem;color:var(--muted);" id="log-count-label"></span>
    </h2>
    <div class="table-wrap">
      <table>
        <thead>
          <tr><th>日付</th><th>機種</th><th>当時の予想TOP3</th><th>TOP3平均</th><th>機種平均</th><th>エッジ</th><th>勝/高設定</th></tr>
        </thead>
        <tbody id="all-logs-tbody"></tbody>
      </table>
    </div>
  </section>
</div>

<script>
const ARCH = #{embedded_json};
const M_ORDER = (ARCH.machine_order && ARCH.machine_order.length) ? ARCH.machine_order : Object.keys(ARCH.machines || {});
const PALETTE = ['#f59e0b', '#38bdf8', '#a78bfa', '#10b981', '#fb7185', '#f97316', '#22d3ee', '#e879f9', '#84cc16', '#facc15', '#60a5fa', '#f472b6'];
const COLORS = {};
M_ORDER.forEach((m, idx) => { COLORS[m] = PALETTE[idx % PALETTE.length]; });

const AVAILABLE_MONTHS = Array.isArray(ARCH.available_months) && ARCH.available_months.length
  ? ARCH.available_months
  : Array.from(new Set((ARCH.all_dates || []).map(d => String(d || '').slice(0, 7)).filter(Boolean)))
      .sort()
      .reverse()
      .map(m => ({ month: m, days: 0 }));

const INLINE_MONTHS = new Set(Array.isArray(ARCH.inline_months) ? ARCH.inline_months : []);

function SHORT(m) {
  return (ARCH.machines[m] && ARCH.machines[m].short_name) || m;
}
function K_GOOD_TH(m) {
  const v = ARCH.machines[m] && ARCH.machines[m].koyaku_good_th;
  if (v !== null && v !== undefined) return Number(v);
  return String(m).includes('ジャグラー') ? 5.82 : 7.15;
}
function RB_GOOD_TH(m) {
  const v = ARCH.machines[m] && ARCH.machines[m].rb_good_th;
  if (v !== null && v !== undefined) return Number(v);
  return String(m).includes('ジャグラー') ? 285 : 370;
}
function fmtMonthLabel(ym) {
  const m = String(ym || '').match(/^(\\d{4})-(\\d{2})$/);
  return m ? `${m[1]}年${Number(m[2])}月` : String(ym || '');
}
function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}
function fmt(n) {
  if (n === null || n === undefined) return '-';
  const v = Number(n);
  if (Number.isNaN(v)) return esc(n);
  return (v > 0 ? '+' : '') + v.toLocaleString('ja-JP');
}

const f = ARCH.data_freshness || {};
const CLOSED_DAYS = Array.isArray(ARCH.closed_days) ? ARCH.closed_days : ((f && f.closed_days) || []);
const CLOSED_MAP = {};
CLOSED_DAYS.forEach(c => { if (c && c.date) CLOSED_MAP[c.date] = c; });

const ALL_DATES_DESC = Array.from(new Set([
  ...(ARCH.all_dates || []),
  ...CLOSED_DAYS.map(c => c.date).filter(d => d && d >= (ARCH.era_start_date || '2025-12-01') && d <= (ARCH.target_date || '9999-12-31'))
])).sort().reverse();

const urlParams = new URLSearchParams(location.search);
const paramDate = urlParams.get('date') || '';
const paramMachine = urlParams.get('machine') || '';
const paramMonth = urlParams.get('month') || '';

let selectedPeriod = 'all';
if (paramMonth && AVAILABLE_MONTHS.some(m => m.month === paramMonth)) {
  selectedPeriod = paramMonth;
}
let selectedMachine = (paramMachine && M_ORDER.includes(paramMachine)) ? paramMachine : 'ALL';
let selectedDate = (paramDate && ALL_DATES_DESC.includes(paramDate)) ? paramDate : (ALL_DATES_DESC[0] || '');

document.getElementById('meta-info').textContent =
  `生成: ${ARCH.generated_at} ／ 対象${M_ORDER.length}機種 ／ 収録検証日: ${(ARCH.all_dates || []).length}日分（ホール最新: ${f.hall_latest_date || '-'} ／ 台番最新: ${f.units_max_date || '-'} ／ 登録済み店休日: ${CLOSED_DAYS.length}日）`;

// Monthly shard lazy loader (transparently loads /data/months/YYYY-MM.json for any older month)
const loadedMonths = new Set(INLINE_MONTHS);
const pendingMonths = {};
const monthShardMap = {};

// Pre-seed inline month data from ARCH.machines
INLINE_MONTHS.forEach(ym => {
  monthShardMap[ym] = { month: ym, machines: {} };
  M_ORDER.forEach(m => {
    const info = ARCH.machines[m];
    if (!info) return;
    monthShardMap[ym].machines[m] = {
      days: info.days || [],
      units_by_date: info.units_by_date || {}
    };
  });
});

async function ensureMonthLoaded(ym) {
  if (!ym || loadedMonths.has(ym)) return monthShardMap[ym] || null;
  if (pendingMonths[ym]) return pendingMonths[ym];
  pendingMonths[ym] = (async () => {
    const resp = await fetch(`/data/months/${encodeURIComponent(ym)}.json`, {
      cache: 'no-store',
      credentials: 'same-origin'
    });
    if (resp.status === 401) throw new Error('AUTH_EXPIRED');
    const raw = await resp.text().catch(() => '');
    let json = null;
    try { json = raw ? JSON.parse(raw) : null; } catch {}
    if (!resp.ok || !json) throw new Error(`HTTP ${resp.status}`);
    monthShardMap[ym] = json;
    loadedMonths.add(ym);
    return json;
  })();
  try {
    return await pendingMonths[ym];
  } finally {
    delete pendingMonths[ym];
  }
}

function getEvalLogsForMachine(m) {
  const info = ARCH.machines[m];
  if (!info) return [];
  if (Array.isArray(info.eval_logs) && info.eval_logs.length) return info.eval_logs;
  return info.days || [];
}

function getFilteredDatesDesc() {
  if (selectedPeriod === 'all') return ALL_DATES_DESC;
  if (selectedPeriod === 'last90') return ALL_DATES_DESC.slice(0, 90);
  if (selectedPeriod === 'last30') return ALL_DATES_DESC.slice(0, 30);
  return ALL_DATES_DESC.filter(d => String(d).startsWith(selectedPeriod + '-'));
}

function getPeriodLabel() {
  if (selectedPeriod === 'all') return `全期間（${ARCH.era_start_date || '2025-12-01'}〜）`;
  if (selectedPeriod === 'last90') return '直近90営業日';
  if (selectedPeriod === 'last30') return '直近30営業日';
  return fmtMonthLabel(selectedPeriod);
}

// 0. Populate Period / Month Selector
const periodSel = document.getElementById('period-select');
periodSel.innerHTML = [
  `<option value="all">全期間（全${(ARCH.all_dates || []).length}日）</option>`,
  `<option value="last90">直近90営業日</option>`,
  `<option value="last30">直近30営業日</option>`,
  ...AVAILABLE_MONTHS.map(m =>
    `<option value="${esc(m.month)}">${esc(fmtMonthLabel(m.month))}${m.days ? `（${m.days}日）` : ''}</option>`
  )
].join('');
periodSel.value = selectedPeriod;

const dateSel = document.getElementById('date-select');

function syncDateSelect(keepCurrentIfValid = true) {
  const datesDesc = getFilteredDatesDesc();
  const pill = document.getElementById('period-days-pill');
  if (pill) pill.textContent = `${getPeriodLabel()}：${datesDesc.length}日`;

  dateSel.innerHTML = datesDesc.map(d => {
    const c = CLOSED_MAP[d];
    return `<option value="${esc(d)}">${esc(d)}${c ? ' 🛌 店休日' : ''}</option>`;
  }).join('');

  if (!datesDesc.length) {
    selectedDate = '';
  } else if (!keepCurrentIfValid || !datesDesc.includes(selectedDate)) {
    selectedDate = datesDesc[0];
  }
  dateSel.value = selectedDate;
}

// 1. Summary Cards (dynamically computed for selected period/month!)
function renderSummaryCards() {
  const datesSet = new Set(getFilteredDatesDesc());
  const isAll = selectedPeriod === 'all';
  const pLbl = isAll ? '通算' : (selectedPeriod === 'last90' ? '直近90日' : (selectedPeriod === 'last30' ? '直近30日' : fmtMonthLabel(selectedPeriod)));

  document.getElementById('summary-grid').innerHTML = M_ORDER.map(m => {
    const info = ARCH.machines[m];
    if (!info) {
      return `
        <div class="sum-card">
          <div class="sum-title">
            <span>${esc(SHORT(m))}</span>
            <span class="pill" style="background:rgba(148,163,184,0.14);color:#cbd5e1;border-color:rgba(148,163,184,0.3);">収集中</span>
          </div>
          <div style="font-size:0.75rem;color:var(--muted);">みんレポ台番データ蓄積後に自動集計されます。</div>
        </div>
      `;
    }
    const s = info.summary || {};
    const logs = getEvalLogsForMachine(m).filter(ev => datesSet.has(ev.date));
    const evalDays = isAll ? (s.eval_days || logs.length) : logs.length;
    let avgEdge = s.avg_edge_medals;
    let winRate = s.top3_win_rate;
    let highRate = s.top3_high_rate;
    let cumEdge = s.cum_edge_medals;
    if (!isAll) {
      if (logs.length > 0) {
        const sumEdge = logs.reduce((a, e) => a + Number(e.edge_medals || 0), 0);
        const totalPicks = logs.reduce((a, e) => a + Math.max(1, (e.top3_units || []).length), 0);
        const totalWins = logs.reduce((a, e) => a + Number(e.top3_win_count || 0), 0);
        const totalHigh = logs.reduce((a, e) => a + Number(e.top3_high_count || 0), 0);
        avgEdge = Math.round((sumEdge / logs.length) * 10) / 10;
        cumEdge = Math.round(sumEdge * 10) / 10;
        winRate = totalPicks > 0 ? Math.round((totalWins / totalPicks) * 1000) / 10 : 0;
        highRate = totalPicks > 0 ? Math.round((totalHigh / totalPicks) * 1000) / 10 : 0;
      } else {
        avgEdge = null; cumEdge = null; winRate = null; highRate = null;
      }
    }
    return `
      <div class="sum-card">
        <div class="sum-title">
          <span><span class="leg-dot" style="background:${COLORS[m]}"></span>${esc(SHORT(m))}</span>
          <span class="pill" style="background:rgba(148,163,184,0.14);color:#cbd5e1;border-color:rgba(148,163,184,0.3);">${evalDays}日検証</span>
        </div>
        <div style="font-size:0.75rem;color:var(--muted);">最終台番データ: <b>${esc(info.latest_unit_date || '-')}</b></div>
        <div class="kpi-row">
          <div class="kpi">
            <div class="kpi-lbl">${esc(pLbl)}エッジ/日</div>
            <div class="kpi-val ${(avgEdge || 0) >= 0 ? 'pos' : 'neg'}">${avgEdge !== null ? fmt(avgEdge) + '枚' : '-'}</div>
          </div>
          <div class="kpi">
            <div class="kpi-lbl">${(s.eval_top_k || 3) === 1 ? '本命勝率' : 'TOP3勝率'}</div>
            <div class="kpi-val">${winRate !== null && winRate !== undefined ? winRate + '%' : '-'}</div>
          </div>
          <div class="kpi">
            <div class="kpi-lbl">高設定率</div>
            <div class="kpi-val" style="color:#fbbf24;">${highRate !== null && highRate !== undefined ? highRate + '%' : '-'}</div>
          </div>
        </div>
        <div style="display:flex;justify-content:space-between;font-size:0.74rem;color:var(--muted);margin-top:8px;padding-top:7px;border-top:1px solid var(--border);">
          <span>${isAll ? `直近7日: <b class="${(s.last7_edge || 0) >= 0 ? 'pos' : 'neg'}">${fmt(s.last7_edge)}枚</b> (${s.last7_win_rate}%)` : `期間累計: <b class="${(cumEdge || 0) >= 0 ? 'pos' : 'neg'}">${cumEdge !== null ? fmt(cumEdge) + '枚' : '-'}</b>`}</span>
          <span>${isAll ? `直近30日: <b class="${(s.last30_edge || 0) >= 0 ? 'pos' : 'neg'}">${fmt(s.last30_edge)}枚</b>` : `通算平均: <b class="${(s.avg_edge_medals || 0) >= 0 ? 'pos' : 'neg'}">${fmt(s.avg_edge_medals)}枚</b>`}</span>
        </div>
      </div>
    `;
  }).join('');
}

// 2. Cumulative Edge SVG Chart (period-aware!)
function renderChart() {
  const datesDesc = getFilteredDatesDesc().filter(d => !CLOSED_MAP[d]);
  const datesAsc = [...datesDesc].reverse();
  const lblEl = document.getElementById('chart-period-label');
  if (lblEl) lblEl.textContent = `表示中：${getPeriodLabel()}（${datesAsc.length}営業日）`;

  if (!datesAsc.length) {
    document.getElementById('chart-legend').innerHTML = '';
    document.getElementById('chart-box').innerHTML = '<div class="muted" style="font-size:0.82rem;padding:12px;">選択期間の検証データがありません。</div>';
    return;
  }
  const datesSet = new Set(datesAsc);
  const W = 740, H = 230, PAD_L = 56, PAD_R = 16, PAD_T = 16, PAD_B = 28;
  const plotW = W - PAD_L - PAD_R, plotH = H - PAD_T - PAD_B;

  let minY = 0, maxY = 0;
  const series = M_ORDER.map(m => {
    const rawCurve = (ARCH.machines[m] && ARCH.machines[m].cum_edge_curve) || [];
    const sub = rawCurve.filter(pt => datesSet.has(pt.date));
    let runCum = 0;
    const byDate = {};
    const periodCurve = sub.map(pt => {
      runCum = Math.round((runCum + Number(pt.edge || 0)) * 10) / 10;
      byDate[pt.date] = runCum;
      if (runCum < minY) minY = runCum;
      if (runCum > maxY) maxY = runCum;
      return { date: pt.date, cum_edge: runCum };
    });
    return { name: m, color: COLORS[m] || '#38bdf8', curve: periodCurve, byDate };
  });
  const padY = Math.max(500, (maxY - minY) * 0.12);
  minY -= padY; maxY += padY;

  const xOf = idx => PAD_L + (datesAsc.length <= 1 ? plotW / 2 : (idx / (datesAsc.length - 1)) * plotW);
  const yOf = val => PAD_T + (1 - (val - minY) / (maxY - minY)) * plotH;
  const zeroY = yOf(0);

  const linesSvg = series.map(s => {
    const pts = [];
    datesAsc.forEach((d, idx) => {
      if (s.byDate[d] !== undefined) pts.push(`${xOf(idx).toFixed(1)},${yOf(s.byDate[d]).toFixed(1)}`);
    });
    if (pts.length === 1) {
      const [cx, cy] = pts[0].split(',');
      return `<circle cx="${cx}" cy="${cy}" r="4" fill="${s.color}" />`;
    }
    return pts.length ? `<polyline fill="none" stroke="${s.color}" stroke-width="2.4" stroke-linejoin="round" points="${pts.join(' ')}" />` : '';
  }).join('');

  const tickIdxs = [0, Math.floor(datesAsc.length / 2), datesAsc.length - 1].filter((v, i, a) => a.indexOf(v) === i);
  const xLabels = tickIdxs.map(i => `<text x="${xOf(i).toFixed(1)}" y="${H - 6}" fill="#94a3b8" font-size="11" text-anchor="middle">${datesAsc[i].slice(2).replace(/-/g,'/')}</text>`).join('');

  document.getElementById('chart-legend').innerHTML = series.map(s => {
    const last = s.curve[s.curve.length - 1];
    return `<span><span class="leg-dot" style="background:${s.color}"></span><b>${esc(SHORT(s.name))}</b>: 期間累計 <b class="${(last?.cum_edge || 0) >= 0 ? 'pos' : 'neg'}">${last ? fmt(last.cum_edge) + '枚' : '-'}</b></span>`;
  }).join('');

  document.getElementById('chart-box').innerHTML = `
    <svg viewBox="0 0 ${W} ${H}" style="width:100%;min-width:520px;height:auto;display:block;background:rgba(15,23,42,0.55);border-radius:10px;">
      <line x1="${PAD_L}" y1="${zeroY.toFixed(1)}" x2="${W - PAD_R}" y2="${zeroY.toFixed(1)}" stroke="rgba(148,163,184,0.45)" stroke-dasharray="4 4" />
      <text x="${PAD_L - 6}" y="${(zeroY + 4).toFixed(1)}" fill="#94a3b8" font-size="10" text-anchor="end">0</text>
      <text x="${PAD_L - 6}" y="${PAD_T + 10}" fill="#34d399" font-size="10" text-anchor="end">${fmt(Math.round(maxY))}</text>
      <text x="${PAD_L - 6}" y="${H - PAD_B}" fill="#fb7185" font-size="10" text-anchor="end">${fmt(Math.round(minY))}</text>
      ${linesSvg}
      ${xLabels}
    </svg>
  `;
}

// 3. Machine Filter Tabs
function renderFilterTabs() {
  const opts = ['ALL', ...M_ORDER];
  document.getElementById('machine-filter').innerHTML = opts.map(opt => {
    const lbl = opt === 'ALL' ? `全${M_ORDER.length}機種` : SHORT(opt);
    return `<button type="button" class="tab-btn ${opt === selectedMachine ? 'active' : ''}" data-mf="${esc(opt)}">${esc(lbl)}</button>`;
  }).join('');
  document.querySelectorAll('[data-mf]').forEach(btn => {
    btn.addEventListener('click', () => {
      selectedMachine = btn.dataset.mf;
      renderFilterTabs();
      renderDayDetail();
      renderAllLogs();
    });
  });
}

function renderPrevMiniSvg(series) {
  if (!series || !series.length) return '';
  const W = 250, H = 56, PAD_L = 8, PAD_R = 8, PAD_T = 8, PAD_B = 13;
  const plotW = W - PAD_L - PAD_R, plotH = H - PAD_T - PAD_B;
  const vals = series.map(d => Number(d.diff || 0));
  let minY = Math.min(0, ...vals), maxY = Math.max(0, ...vals);
  const span = Math.max(800, maxY - minY);
  minY -= span * 0.14; maxY += span * 0.14;
  const xOf = i => PAD_L + (series.length <= 1 ? plotW / 2 : (i / (series.length - 1)) * plotW);
  const yOf = v => PAD_T + (1 - (v - minY) / (maxY - minY)) * plotH;
  const zY = yOf(0);
  const pts = series.map((d, i) => `${xOf(i).toFixed(1)},${yOf(Number(d.diff || 0)).toFixed(1)}`).join(' ');
  const dots = series.map((d, i) => {
    const v = Number(d.diff || 0);
    const col = v >= 0 ? '#10b981' : '#f43f5e';
    const lbl = d.date ? d.date.slice(5).replace('-', '/') : '';
    return `<circle cx="${xOf(i).toFixed(1)}" cy="${yOf(v).toFixed(1)}" r="2.8" fill="${col}" />`
      + (i === 0 || i === series.length - 1 ? `<text x="${xOf(i).toFixed(1)}" y="${H - 2}" fill="#94a3b8" font-size="8" text-anchor="${i === 0 ? 'start' : 'end'}">${esc(lbl)}</text>` : '');
  }).join('');
  const prevLast = series[series.length - 1];
  return `
    <div class="mini-chart-wrap">
      <div class="mini-chart-hdr">
        <span>📈 前日までの${series.length}日間差枚推移</span>
        <span>前日: <b class="${Number(prevLast.diff) >= 0 ? 'pos' : 'neg'}">${fmt(prevLast.diff)}枚</b></span>
      </div>
      <svg viewBox="0 0 ${W} ${H}" style="width:100%;height:auto;display:block;">
        <line x1="${PAD_L}" y1="${zY.toFixed(1)}" x2="${W - PAD_R}" y2="${zY.toFixed(1)}" stroke="rgba(148,163,184,0.4)" stroke-dasharray="3 3" />
        <polyline fill="none" stroke="#38bdf8" stroke-width="1.8" stroke-linejoin="round" points="${pts}" />
        ${dots}
      </svg>
    </div>
  `;
}

const top10ModeByMachine = {};

function renderAllUnitsTable(compactRows, predRankMap, kLabel, rbGoodTh, kGoodTh) {
  if (!compactRows || !compactRows.length) {
    return '<div class="muted" style="font-size:0.78rem;">全台データがありません</div>';
  }
  const trs = compactRows.map(r => {
    const rbHi = r.rd && Number(r.rd) <= rbGoodTh;
    const kHi = r.ek && Number(r.ek) <= kGoodTh;
    const pRank = predRankMap ? predRankMap[String(r.u)] : null;
    const tags = [];
    if (r.hi) tags.push('<span class="badge b-high">高設定</span>');
    if (r.hv) tags.push('<span class="badge b-hv">隠れV</span>');
    if (r.tr) tags.push('<span class="badge b-loss">罠</span>');
    if (pRank && pRank <= 5) {
      tags.push(`<span class="pick-badge-mini">当日予想#${pRank}</span>`);
    }
    return `
      <tr style="cursor:default;">
        <td><b>${r.u}番</b></td>
        <td>${Number(r.g || 0).toLocaleString()}G</td>
        <td class="${r.d >= 0 ? 'pos' : 'neg'}">${fmt(r.d)}枚</td>
        <td>${r.pr !== null && r.pr !== undefined ? r.pr + '%' : '-'}</td>
        <td><b>${esc(r.gs || '-')}</b></td>
        <td>${esc(r.bp || '-')} <span class="muted">(${r.bb ?? 0})</span></td>
        <td style="${rbHi ? 'color:#fbbf24;font-weight:800;' : ''}">${esc(r.rp || '-')} <span class="muted">(${r.rb ?? 0})</span></td>
        <td style="${kHi ? 'color:#c4b5fd;font-weight:800;' : ''}">${r.ek ? '1/' + r.ek : '-'}</td>
        <td>${pRank ? '#' + pRank : '-'} ${tags.join(' ')}</td>
      </tr>
    `;
  }).join('');
  return `
    <div class="table-wrap" style="max-height:460px;">
      <table style="min-width:700px;">
        <thead>
          <tr><th>台番</th><th>総回転数</th><th>差枚</th><th>出率</th><th>合算</th><th>BIG確率(回)</th><th>REG確率(回)</th><th>${esc(kLabel)}確率</th><th>当日予想/判定</th></tr>
        </thead>
        <tbody>${trs}</tbody>
      </table>
    </div>
  `;
}

function renderTop10Table(rows, kLabel, rbGoodTh, kGoodTh) {
  if (!rows || !rows.length) {
    return '<div class="muted" style="font-size:0.78rem;">データがありません</div>';
  }
  const trs = rows.map(r => {
    const rbHi = r.rb_denom && Number(r.rb_denom) <= rbGoodTh;
    const kHi = r.est_koyaku && Number(r.est_koyaku) <= kGoodTh;
    const tags = [];
    if (r.is_high) tags.push('<span class="badge b-high">高設定</span>');
    if (r.is_hidden_v) tags.push('<span class="badge b-hv">隠れV</span>');
    if (r.is_trap) tags.push('<span class="badge b-loss">罠</span>');
    if (r.predicted_rank_today && r.predicted_rank_today <= 5) {
      tags.push(`<span class="pick-badge-mini">当日予想#${r.predicted_rank_today}</span>`);
    }
    return `
      <tr style="cursor:default;">
        <td><b>${r.rank}位</b></td>
        <td><b>${r.unit_no}番</b></td>
        <td class="${r.diff >= 0 ? 'pos' : 'neg'}">${fmt(r.diff)}枚</td>
        <td>${Number(r.games || 0).toLocaleString()}G</td>
        <td><b>${esc(r.gassan || '-')}</b></td>
        <td>${esc(r.bb_prob || '-')} <span class="muted">(${r.bb ?? 0})</span></td>
        <td style="${rbHi ? 'color:#fbbf24;font-weight:800;' : ''}">${esc(r.rb_prob || '-')} <span class="muted">(${r.rb ?? 0})</span></td>
        <td style="${kHi ? 'color:#c4b5fd;font-weight:800;' : ''}">${r.est_koyaku ? '1/' + r.est_koyaku : '-'}</td>
        <td>${tags.join(' ') || '-'}</td>
      </tr>
    `;
  }).join('');
  return `
    <div class="table-wrap" style="max-height:320px;">
      <table style="min-width:640px;">
        <thead>
          <tr><th>順位</th><th>台番</th><th>差枚</th><th>G数</th><th>合算</th><th>BIG確率</th><th>REG確率</th><th>${esc(kLabel)}確率</th><th>判定/当日予想</th></tr>
        </thead>
        <tbody>${trs}</tbody>
      </table>
    </div>
  `;
}

let renderDetailSeq = 0;

async function renderDayDetail() {
  const seq = ++renderDetailSeq;
  const container = document.getElementById('day-detail-container');
  if (!selectedDate) {
    container.innerHTML = '<div class="day-box muted" style="font-size:0.84rem;">検証データが蓄積され次第（3営業日分〜）日別答え合わせが表示されます。</div>';
    return;
  }
  if (CLOSED_MAP[selectedDate]) {
    const ci = CLOSED_MAP[selectedDate];
    container.innerHTML = `
      <div class="day-box" style="border-color:rgba(129,140,248,0.55);background:rgba(99,102,241,0.12);">
        <div class="day-title" style="color:#e0e7ff;">🛌 ${esc(selectedDate)} — 店休日（営業なし）</div>
        <div style="font-size:0.84rem;color:#c7d2fe;margin-top:6px;">
          登録理由: <b>${esc(ci.reason || '店休日')}</b><br>
          店休日のためみんレポのデータ更新・予想検証はありません（欠損エラーではなく正常状態です）。
        </div>
      </div>
    `;
    return;
  }

  const ym = selectedDate.slice(0, 7);
  if (!loadedMonths.has(ym)) {
    container.innerHTML = `<div class="status-box">⏳ ${esc(fmtMonthLabel(ym))}（${esc(selectedDate)}）の詳細データを読み込み中…</div>`;
    try {
      await ensureMonthLoaded(ym);
    } catch (err) {
      if (seq !== renderDetailSeq) return;
      if (err && err.message === 'AUTH_EXPIRED') {
        container.innerHTML = `<div class="status-box err">🔒 ログインの有効期限が切れました。<button type="button" class="btn btn-primary" style="margin-left:8px;padding:6px 10px;" onclick="location.reload()">再読み込みしてログイン</button></div>`;
      } else {
        container.innerHTML = `<div class="status-box err">⚠ ${esc(fmtMonthLabel(ym))}のデータ読み込みに失敗しました（${esc(err?.message || '通信エラー')}）。<button type="button" class="btn" style="margin-left:8px;padding:6px 10px;" id="btn-retry-detail">再試行</button></div>`;
        const rbtn = document.getElementById('btn-retry-detail');
        if (rbtn) rbtn.addEventListener('click', () => renderDayDetail());
      }
      return;
    }
    if (seq !== renderDetailSeq) return;
  }

  const shard = monthShardMap[ym] || { machines: {} };
  const targetMachines = selectedMachine === 'ALL' ? M_ORDER : [selectedMachine];
  const blocks = targetMachines.map(m => {
    const info = ARCH.machines[m];
    if (!info) {
      return `<div class="day-box"><div class="day-title">${esc(SHORT(m))}</div><div class="muted" style="font-size:0.8rem;margin-top:4px;">みんレポ台番データ蓄積後に検証ログが表示されます</div></div>`;
    }
    const shardM = (shard.machines && shard.machines[m]) || null;
    const daysList = (shardM && Array.isArray(shardM.days)) ? shardM.days : (info.days || []);
    const dayObj = daysList.find(d => d.date === selectedDate);
    if (!dayObj) {
      return `<div class="day-box"><div class="day-title">${esc(SHORT(m))}</div><div class="muted" style="font-size:0.8rem;margin-top:4px;">${esc(selectedDate)} の検証データはありません（未導入期間またはデータなし日）</div></div>`;
    }
    const rbGoodTh = RB_GOOD_TH(m);
    const kGoodTh = K_GOOD_TH(m);

    const picksHtml = (dayObj.picks || []).map(p => {
      const boxCls = p.actual_is_high ? 'hit-high' : (p.actual_is_win ? 'hit-win' : '');
      let resBadge = '<span class="badge b-loss">❌ マイナス</span>';
      if (p.actual_is_high) resBadge = '<span class="badge b-high">🎯 高設定的中</span>';
      else if (p.actual_is_win) resBadge = '<span class="badge b-win">✅ プラス勝利</span>';
      else if (p.actual_is_hidden_v) resBadge = '<span class="badge b-hv">💎 隠れV不発</span>';
      const negTxt = p.consec_neg_days >= 3 ? ` / 🔥${p.consec_neg_days}連凹み` : '';
      const rbHi = p.actual_rb_denom && Number(p.actual_rb_denom) <= rbGoodTh;
      const kHi = p.actual_koyaku && Number(p.actual_koyaku) <= kGoodTh;
      const prevTxt = p.prev_day
        ? `前日(${esc(p.prev_day.date.slice(5).replace('-','/'))}): ${fmt(p.prev_day.diff)}枚 / ${Number(p.prev_day.games||0).toLocaleString()}G / 合算${esc(p.prev_day.gassan||'-')} / B${esc(p.prev_day.bb_prob||'-')} / R${esc(p.prev_day.rb_prob||'-')}${p.prev_day.est_koyaku ? ' / ' + esc(dayObj.koyaku_label) + '1/' + p.prev_day.est_koyaku : ''}`
        : '';
      return `
        <div class="pick-item ${boxCls}">
          <div class="pick-top">
            <span class="pick-unit">#${p.rank} ${p.unit_no}番台 <span style="font-size:0.78rem;color:var(--muted);">(${esc(p.grade)}:${p.score}${negTxt})</span></span>
            ${resBadge}
          </div>
          <div class="pick-actual">
            当日実績: <b class="${p.actual_diff > 0 ? 'pos' : 'neg'}">${fmt(p.actual_diff)}枚</b> ／ ${Number(p.actual_games || 0).toLocaleString()}G
          </div>
          <div class="prob-grid">
            <div class="prob-cell">
              <div class="prob-lbl">合算</div>
              <div class="prob-val">${esc(p.actual_gassan || '-')}</div>
            </div>
            <div class="prob-cell">
              <div class="prob-lbl">BIG (${p.actual_bb ?? 0})</div>
              <div class="prob-val">${esc(p.actual_bb_prob || '-')}</div>
            </div>
            <div class="prob-cell ${rbHi ? 'rb-hi' : ''}">
              <div class="prob-lbl">REG (${p.actual_rb ?? 0})${rbHi ? '★' : ''}</div>
              <div class="prob-val" style="${rbHi ? 'color:#fbbf24;' : ''}">${esc(p.actual_rb_prob || '-')}</div>
            </div>
            <div class="prob-cell ${kHi ? 'k-hi' : ''}">
              <div class="prob-lbl">${esc(dayObj.koyaku_label)}</div>
              <div class="prob-val" style="${kHi ? 'color:#c4b5fd;' : ''}">${p.actual_koyaku ? '1/' + p.actual_koyaku : '-'}</div>
            </div>
          </div>
          ${prevTxt ? `<div style="font-size:0.71rem;color:var(--muted);margin-bottom:4px;">${prevTxt}</div>` : ''}
          ${renderPrevMiniSvg(p.prev_7d_series || [])}
          <div class="pick-reasons">当時の根拠: ${esc((p.reasons || []).join(' / ') || '-')}</div>
        </div>
      `;
    }).join('');

    const tMode = top10ModeByMachine[m] || 'prev_all';
    const unitsByDate = (shardM && shardM.units_by_date) ? shardM.units_by_date : (info.units_by_date || {});
    let tableTitle = '';
    let tableHtml = '';
    if (tMode === 'prev_all') {
      const pAll = (dayObj.prev_date && unitsByDate[dayObj.prev_date]) ? unitsByDate[dayObj.prev_date] : [];
      tableTitle = `📋 前日(${esc(dayObj.prev_date || '-')}) 全台詳細データ（台番号順・全${pAll.length}台）`;
      tableHtml = renderAllUnitsTable(pAll, dayObj.pred_rank_map, dayObj.koyaku_label || '小役', rbGoodTh, kGoodTh);
    } else if (tMode === 'today_all') {
      const tAll = unitsByDate[dayObj.date] || [];
      tableTitle = `📋 当日(${esc(dayObj.date)}) 全台実測データ（台番号順・全${tAll.length}台）`;
      tableHtml = renderAllUnitsTable(tAll, dayObj.pred_rank_map, dayObj.koyaku_label || '小役', rbGoodTh, kGoodTh);
    } else if (tMode === 'today') {
      tableTitle = `🎯 当日(${esc(dayObj.date)}) 差枚数 TOP10`;
      tableHtml = renderTop10Table(dayObj.today_actual_top10 || [], dayObj.koyaku_label || '小役', rbGoodTh, kGoodTh);
    } else {
      tableTitle = `🏆 前日(${esc(dayObj.prev_date || '-')}) 差枚数 TOP10（予想の前提データ）`;
      tableHtml = renderTop10Table(dayObj.prev_day_top10 || [], dayObj.koyaku_label || '小役', rbGoodTh, kGoodTh);
    }

    const evK = dayObj.eval_top_k || (dayObj.top3_units || []).length || 3;
    const evLbl = evK === 1 ? '本命(TOP1)' : `TOP${evK}平均`;

    return `
      <div class="day-box">
        <div class="day-head">
          <div class="day-title">${esc(dayObj.date)}(${esc(dayObj.dow)}) — ${esc(m)}</div>
          <div style="font-size:0.82rem;">
            ${evLbl} <b class="${dayObj.top3_avg_diff > 0 ? 'pos' : 'neg'}">${fmt(dayObj.top3_avg_diff)}枚</b>
            vs 機種平均 <b class="${dayObj.machine_avg_diff > 0 ? 'pos' : 'muted'}">${fmt(dayObj.machine_avg_diff)}枚</b>
            （エッジ <b class="${dayObj.edge_medals >= 0 ? 'pos' : 'neg'}">${fmt(dayObj.edge_medals)}枚</b> ／ 勝${dayObj.top3_win_count}/${evK}・高${dayObj.top3_high_count}）
          </div>
        </div>
        <div class="pick-list">${picksHtml}</div>
        <div class="top10-box">
          <div class="top10-head">
            <div style="font-size:0.84rem;font-weight:800;color:#e2e8f0;">${tableTitle}</div>
            <div style="display:flex;gap:6px;flex-wrap:wrap;">
              <button type="button" class="sub-tab-btn ${tMode === 'prev_all' ? 'active' : ''}" data-t10-m="${esc(m)}" data-t10-mode="prev_all">前日全台(台番順)</button>
              <button type="button" class="sub-tab-btn ${tMode === 'today_all' ? 'active' : ''}" data-t10-m="${esc(m)}" data-t10-mode="today_all">当日全台(台番順)</button>
              <button type="button" class="sub-tab-btn ${tMode === 'prev' ? 'active' : ''}" data-t10-m="${esc(m)}" data-t10-mode="prev">前日差枚TOP10</button>
              <button type="button" class="sub-tab-btn ${tMode === 'today' ? 'active' : ''}" data-t10-m="${esc(m)}" data-t10-mode="today">当日実測TOP10</button>
            </div>
          </div>
          ${tableHtml}
        </div>
      </div>
    `;
  }).join('');
  container.innerHTML = blocks;
  document.querySelectorAll('[data-t10-m]').forEach(btn => {
    btn.addEventListener('click', () => {
      top10ModeByMachine[btn.dataset.t10M] = btn.dataset.t10Mode;
      renderDayDetail();
    });
  });
}

function renderAllLogs() {
  const rows = [];
  const targetMachines = selectedMachine === 'ALL' ? M_ORDER : [selectedMachine];
  const dowJp = ['日', '月', '火', '水', '木', '金', '土'];
  const datesDesc = getFilteredDatesDesc();

  // Build quick lookup map per machine from full eval_logs (covers ALL 360+ days!)
  const logMapByMachine = {};
  targetMachines.forEach(m => {
    const map = {};
    getEvalLogsForMachine(m).forEach(ev => { map[ev.date] = ev; });
    logMapByMachine[m] = map;
  });

  datesDesc.forEach(d => {
    if (CLOSED_MAP[d]) {
      const [y, mo, da] = d.split('-').map(Number);
      rows.push({
        _closed: true,
        date: d,
        dow: dowJp[new Date(Date.UTC(y, mo - 1, da)).getUTCDay()] || '',
        reason: CLOSED_MAP[d].reason || '店休日'
      });
      return;
    }
    targetMachines.forEach(m => {
      const ev = logMapByMachine[m] && logMapByMachine[m][d];
      if (ev) rows.push(ev);
    });
  });

  document.getElementById('log-count-label').textContent = `${getPeriodLabel()}：全 ${rows.length} 件`;
  document.getElementById('all-logs-tbody').innerHTML = rows.map(ev => {
    if (ev._closed) {
      return `
        <tr class="${ev.date === selectedDate ? 'active-row' : ''}" style="background:rgba(99,102,241,0.11);color:#c7d2fe;" data-jump-date="${esc(ev.date)}">
          <td style="white-space:nowrap;"><b>🛌 ${esc(ev.date.slice(2).replace(/-/g,'/'))}(${esc(ev.dow)})</b></td>
          <td colspan="6"><span class="badge" style="background:rgba(99,102,241,0.24);color:#c7d2fe;border:1px solid rgba(129,140,248,0.5);">店休日</span> ${esc(ev.reason)}（営業なし・正常スキップ）</td>
        </tr>
      `;
    }
    const evDenom = ev.eval_top_k || (ev.top3_units || []).length || 3;
    return `
      <tr class="${ev.date === selectedDate ? 'active-row' : ''}" data-jump-date="${esc(ev.date)}">
        <td style="white-space:nowrap;"><b>${esc(ev.date.slice(2).replace(/-/g,'/'))}(${esc(ev.dow)})</b></td>
        <td style="white-space:nowrap;">${esc(SHORT(ev.machine_name))}</td>
        <td>${(ev.top3_units || []).map(u => u + '番').join(', ')}</td>
        <td class="${ev.top3_avg_diff > 0 ? 'pos' : 'neg'}">${fmt(ev.top3_avg_diff)}</td>
        <td class="${ev.machine_avg_diff > 0 ? 'pos' : 'muted'}">${fmt(ev.machine_avg_diff)}</td>
        <td class="${ev.edge_medals >= 0 ? 'pos' : 'neg'}">${fmt(ev.edge_medals)}</td>
        <td>${ev.top3_win_count}/${evDenom} (高${ev.top3_high_count})</td>
      </tr>
    `;
  }).join('');
  document.querySelectorAll('[data-jump-date]').forEach(tr => {
    tr.addEventListener('click', () => {
      selectedDate = tr.dataset.jumpDate;
      dateSel.value = selectedDate;
      renderDayDetail();
      renderAllLogs();
      document.getElementById('detail-section').scrollIntoView({ behavior: 'smooth', block: 'start' });
    });
  });
}

periodSel.addEventListener('change', () => {
  selectedPeriod = periodSel.value;
  syncDateSelect(false);
  renderSummaryCards();
  renderChart();
  renderDayDetail();
  renderAllLogs();
});

dateSel.addEventListener('change', () => {
  selectedDate = dateSel.value;
  renderDayDetail();
  renderAllLogs();
});
document.getElementById('btn-prev-day').addEventListener('click', () => {
  const datesDesc = getFilteredDatesDesc();
  const idx = datesDesc.indexOf(selectedDate);
  if (idx >= 0 && idx < datesDesc.length - 1) {
    selectedDate = datesDesc[idx + 1];
    dateSel.value = selectedDate;
    renderDayDetail();
    renderAllLogs();
  }
});
document.getElementById('btn-next-day').addEventListener('click', () => {
  const datesDesc = getFilteredDatesDesc();
  const idx = datesDesc.indexOf(selectedDate);
  if (idx > 0) {
    selectedDate = datesDesc[idx - 1];
    dateSel.value = selectedDate;
    renderDayDetail();
    renderAllLogs();
  }
});

syncDateSelect(true);
renderSummaryCards();
renderChart();
renderFilterTabs();
renderDayDetail();
renderAllLogs();
</script>
</body>
</html>
HTML

out_path = File.join(WEB_DIR, "history.html")
File.write(out_path, html)
puts JSON.pretty_generate({ status: "ok", history_path: out_path, bytes: html.bytesize })
