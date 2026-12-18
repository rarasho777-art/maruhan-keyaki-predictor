#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
ANALYSIS_PATH = File.join(ROOT, "data", "latest_analysis.json")
UNIT_ANALYSIS_PATH = File.join(ROOT, "data", "latest_unit_analysis.json")
DAY_EXP_PATH = File.join(ROOT, "data", "latest_day_expectation.json")
CLOSED_DAYS_PATH = File.join(ROOT, "data", "closed_days.json")
USER_NOTES_PATH = File.join(ROOT, "data", "user_notes.txt")
CONFIG_PATH = File.join(ROOT, "config.json")
WEB_DIR = File.join(ROOT, "web")
FileUtils.mkdir_p(WEB_DIR)

data = JSON.parse(File.read(ANALYSIS_PATH, encoding: "UTF-8"))
unit_data = File.exist?(UNIT_ANALYSIS_PATH) ? JSON.parse(File.read(UNIT_ANALYSIS_PATH, encoding: "UTF-8")) : { "machines" => {}, "all_evaluations" => [] }
day_exp = File.exist?(DAY_EXP_PATH) ? JSON.parse(File.read(DAY_EXP_PATH, encoding: "UTF-8")) : {}
closed_days_raw = File.exist?(CLOSED_DAYS_PATH) ? JSON.parse(File.read(CLOSED_DAYS_PATH, encoding: "UTF-8")) : { "closed_days" => [] }
config = JSON.parse(File.read(CONFIG_PATH, encoding: "UTF-8"))

STORE_NAME = config["store_name"] || "マルハン水戸けやき台店"
STORE_SHORT = config["store_short_name"] || STORE_NAME
ERA_START = config["era_start_date"] || "2025-12-01"
ERA_SHORT = ERA_START[5, 5].tr("-", "/").sub(/\A0/, "").gsub("/0", "/")
CF_URL = (config["cloudflare_pages_url"] || "https://maruhan-keyaki-predictor.pages.dev").sub(%r{/\z}, "")
X_ACCOUNTS = Array(config["x_accounts"])
X_ACCOUNT_LABEL = config["x_account"] || X_ACCOUNTS.map { |a| a["handle"] }.join(" / ")

user_notes = begin
  if File.exist?(USER_NOTES_PATH)
    list = []
    File.read(USER_NOTES_PATH, encoding: "UTF-8").encode("UTF-8", invalid: :replace, undef: :replace, replace: "").each_line do |raw_line|
      line = raw_line.strip
      next if line.empty? || line.start_with?("#")
      if line =~ /\A\[(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2})\]\s+\[([^\]]+)\]\s+(.+)\z/
        list << { "created_at" => Regexp.last_match(1), "source" => Regexp.last_match(2), "text" => Regexp.last_match(3).strip }
      else
        list << { "created_at" => "", "source" => "note", "text" => line }
      end
    end
    list.last(25).reverse
  else
    Array(data["user_notes"])
  end
rescue StandardError
  []
end

data["store_name"] ||= STORE_NAME
data["store_short_name"] ||= STORE_SHORT
data["era_start_date"] ||= ERA_START
data["era_short"] = ERA_SHORT
data["cloudflare_pages_url"] = CF_URL
data["spreadsheet_url"] = config["spreadsheet_id"].to_s.empty? ? "" : "https://docs.google.com/spreadsheets/d/#{config['spreadsheet_id']}/edit"
data["minrepo_tag_url"] = config["minrepo_tag_url"]
data["x_url"] = config["x_url"]
data["x_accounts"] = X_ACCOUNTS
data["unit_analysis"] = unit_data
data["day_expectation"] = day_exp
data["closed_days"] = Array(closed_days_raw["closed_days"]).sort_by { |c| c["date"].to_s }
data["user_notes"] = user_notes

# Build compact edge-ready AI advisor context JSON (web/ai_context.json)
compact_machines = {}
(unit_data["machines"] || {}).each do |m_name, info|
  compact_machines[m_name] = {
    "short_name" => info["short_name"],
    "category" => info["category"],
    "unit_count" => info["unit_count"],
    "latest_unit_date" => info["latest_unit_date"],
    "koyaku_label" => info["koyaku_label"],
    "koyaku_model_label" => info["koyaku_model_label"],
    "is_fallback_model" => info["is_fallback_model"],
    "top_picks" => Array(info["top_picks"]).first(5).map do |u|
      st = u["stats"] || {}
      {
        "rank" => u["rank"],
        "unit_no" => u["unit_no"],
        "grade" => u["grade"],
        "score" => u["score"],
        "is_corner" => u["is_corner"],
        "tags" => u["tags"],
        "reasons" => u["reasons"],
        "latest_date" => st["latest_date"],
        "latest_diff" => st["latest_diff"],
        "latest_games" => st["latest_games"],
        "latest_gassan" => st["latest_gassan"],
        "latest_bb_prob" => st["latest_bb_prob"],
        "latest_rb_prob" => st["latest_rb_prob"],
        "latest_koyaku" => st["latest_koyaku"],
        "cum3_diff" => st["cum3_diff"],
        "consec_neg_days" => st["consec_neg_days"],
        "neg_streak_cum_diff" => st["neg_streak_cum_diff"],
        "recent_5_days" => u["recent_5_days"]
      }
    end,
    "caution_units" => Array(info["caution_units"]).first(4).map { |c| { "unit_no" => c["unit_no"], "warnings" => c["warnings"] } },
    "learning_summary" => {
      "eval_days" => info.dig("learning", "eval_days"),
      "avg_edge_medals" => info.dig("learning", "avg_edge_medals"),
      "top3_win_rate" => info.dig("learning", "top3_win_rate"),
      "top3_high_rate" => info.dig("learning", "top3_high_rate"),
      "learned_insight" => info.dig("learning", "learned_insight"),
      "weights" => Array(info.dig("learning", "weights")).first(5)
    },
    "rule_audit_checklist" => Array(info.dig("rule_audit", "daily_checklist")).first(4),
    "dip_bias_check" => info.dig("rule_audit", "dip_bias_check")
  }
end

compact_by_machine_exp = {}
(day_exp["by_machine"] || {}).each do |m_name, md|
  compact_by_machine_exp[m_name] = {
    "short_name" => md["short_name"],
    "category" => md["category"],
    "note" => md["note"],
    "today_judgement" => md["today_judgement"],
    "forecast_7d" => md["forecast_7d"],
    "best_conditions" => Array(md["best_conditions"]).first(3),
    "worst_conditions" => Array(md["worst_conditions"]).first(3),
    "post_closed" => md.dig("special_stats", "post_closed")
  }
end

ai_context = {
  "store_name" => STORE_NAME,
  "store_short_name" => STORE_SHORT,
  "era_start_date" => ERA_START,
  "x_account" => X_ACCOUNT_LABEL,
  "focus_machine_patterns" => config["focus_machine_patterns"] || ["ハナハナ", "ジャグラー"],
  "focus_machine_names" => data["focus_machine_names"] || [],
  "target_date" => data["target_date"],
  "target_dow" => data["target_dow"],
  "generated_at" => data["generated_at"],
  "data_freshness" => unit_data["data_freshness"],
  "today_judgement" => day_exp["today_judgement"],
  "forecast_7d" => day_exp["forecast_7d"],
  "by_machine_expectation" => compact_by_machine_exp,
  "matsu_ranking" => Array(data["matsu_ranking"]).first(5),
  "machines" => compact_machines,
  "x_latest_posts" => Array(data.dig("x_summary", "latest_posts")).first(10),
  "latest_line_messages" => Array(day_exp["latest_line_messages"]).first(10),
  "x_line_signal_stats" => Array(day_exp["x_signal_stats_era"]).first(10),
  "recent_daily" => Array(data["recent_daily"]).first(14),
  "closed_days" => data["closed_days"],
  "user_notes" => user_notes
}
ai_context_path = File.join(WEB_DIR, "ai_context.json")
File.write(ai_context_path, JSON.generate(ai_context))

embedded_json = JSON.generate(data).gsub("</", "<\\/")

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
<meta name="apple-mobile-web-app-title" content="#{STORE_SHORT}予想">
<link rel="icon" href="data:image/svg+xml,<svg xmlns=%22http://www.w3.org/2000/svg%22 viewBox=%220 0 100 100%22><rect width=%22100%22 height=%22100%22 rx=%2222%22 fill=%22%230f172a%22/><text x=%2250%22 y=%2268%22 font-size=%2258%22 text-anchor=%22middle%22>🌺</text></svg>">
<title>#{STORE_NAME} ハナハナ＆ジャグラー全機種 勝負日判定＆台番号予想</title>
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
    padding: 24px 16px 64px;
  }
  .container { max-width: 1360px; margin: 0 auto; }
  header {
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: flex-end;
    gap: 16px; margin-bottom: 18px; padding-bottom: 16px;
    border-bottom: 1px solid var(--border);
  }
  .title-wrap h1 {
    font-size: clamp(1.2rem, 2.3vw, 1.78rem); font-weight: 800; letter-spacing: -0.02em;
    display: flex; flex-wrap: wrap; align-items: center; gap: 8px;
  }
  .pill {
    display: inline-flex; align-items: center; gap: 5px;
    padding: 4px 10px; border-radius: 999px; font-size: 0.73rem; font-weight: 700;
    background: rgba(56, 189, 248, 0.15); color: var(--accent); border: 1px solid rgba(56, 189, 248, 0.3);
  }
  .pill-gold { background: rgba(245, 158, 11, 0.18); color: #fbbf24; border: 1px solid rgba(245, 158, 11, 0.35); }
  .pill-green { background: rgba(16, 185, 129, 0.18); color: #34d399; border: 1px solid rgba(16, 185, 129, 0.35); }
  .meta-line { color: var(--muted); font-size: 0.82rem; margin-top: 6px; }
  .links { display: flex; flex-wrap: wrap; gap: 8px; }
  .btn {
    display: inline-flex; align-items: center; gap: 6px;
    padding: 9px 13px; border-radius: 10px; font-size: 0.82rem; font-weight: 600;
    text-decoration: none; color: var(--text); background: var(--surface-2);
    border: 1px solid var(--border); transition: all .15s ease;
  }
  .btn:hover { border-color: var(--accent); transform: translateY(-1px); }
  .btn-primary { background: linear-gradient(135deg, #0284c7, #2563eb); border-color: transparent; }

  .verdict-subbar {
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 10px;
    padding: 11px 16px; border-radius: 12px; margin-bottom: 12px;
    background: rgba(30, 41, 59, 0.65); border: 1px solid var(--border); font-size: 0.83rem;
  }
  .cat-filter-row {
    display: flex; flex-wrap: wrap; gap: 8px; align-items: center; margin-bottom: 12px;
  }
  .cat-btn {
    padding: 7px 14px; border-radius: 999px; font-size: 0.8rem; font-weight: 700;
    background: var(--surface-2); color: var(--muted); border: 1px solid var(--border); cursor: pointer;
    transition: all .15s ease;
  }
  .cat-btn.active {
    background: linear-gradient(135deg, rgba(245,158,11,0.24), rgba(56,189,248,0.2));
    color: #fff; border-color: var(--gold);
  }
  .verdict-3m-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(285px, 1fr)); gap: 12px; margin-bottom: 20px; }
  .vm-card {
    border-radius: 16px; padding: 15px 16px; border: 1px solid var(--border);
    cursor: pointer; transition: transform .15s ease, border-color .15s ease;
    display: flex; flex-direction: column; justify-content: space-between;
  }
  .vm-card:hover { transform: translateY(-2px); }
  .vm-card.selected { box-shadow: 0 0 0 2px var(--gold); }
  .v-GO { background: linear-gradient(135deg, rgba(245,158,11,0.24), rgba(239,68,68,0.16)); border-color: rgba(245,158,11,0.65); }
  .v-PLAY { background: linear-gradient(135deg, rgba(16,185,129,0.20), rgba(14,165,233,0.13)); border-color: rgba(16,185,129,0.55); }
  .v-CAUTION { background: linear-gradient(135deg, rgba(234,179,8,0.14), rgba(30,41,59,0.88)); border-color: rgba(234,179,8,0.45); }
  .v-SKIP { background: linear-gradient(135deg, rgba(244,63,94,0.20), rgba(30,41,59,0.90)); border-color: rgba(244,63,94,0.55); }
  .v-CLOSED { background: linear-gradient(135deg, rgba(99,102,241,0.18), rgba(30,41,59,0.92)); border-color: rgba(129,140,248,0.5); }
  .closed-day-hero {
    padding: 14px 16px; border-radius: 14px; margin-bottom: 14px;
    background: linear-gradient(135deg, rgba(99,102,241,0.22), rgba(15,23,42,0.92));
    border: 1px solid rgba(129,140,248,0.55); color: #e0e7ff; font-size: 0.86rem;
  }
  .vm-top { display: flex; justify-content: space-between; align-items: flex-start; gap: 10px; }
  .vm-name { font-size: 0.94rem; font-weight: 800; color: #f8fafc; }
  .vm-note { font-size: 0.71rem; color: var(--muted); margin-top: 2px; }
  .vm-score { font-size: 1.72rem; font-weight: 900; line-height: 1.05; text-align: right; white-space: nowrap; }
  .vm-verdict { font-size: 1.02rem; font-weight: 900; margin-top: 7px; }
  .vm-pick { margin-top: 10px; padding-top: 8px; border-top: 1px solid rgba(148,163,184,0.18); font-size: 0.78rem; color: #fde68a; }

  .card {
    background: rgba(17, 24, 39, 0.9); backdrop-filter: blur(10px);
    border: 1px solid var(--border); border-radius: 16px; padding: 20px; margin-bottom: 20px;
  }
  .card h2 {
    font-size: 1.04rem; font-weight: 800; color: var(--text);
    display: flex; flex-wrap: wrap; align-items: center; justify-content: space-between; gap: 8px;
    margin-bottom: 14px;
  }
  .label { font-size: 0.76rem; color: var(--muted); letter-spacing: 0.04em; }

  .cal-7d { display: grid; grid-template-columns: repeat(7, 1fr); gap: 8px; }
  @media (max-width: 1100px) { .cal-7d { grid-template-columns: repeat(auto-fit, minmax(165px, 1fr)); } }
  .cal-day {
    padding: 10px 8px; border-radius: 12px;
    background: rgba(15,23,42,0.78); border: 1px solid var(--border);
  }
  .cal-day.today { border-color: rgba(245,158,11,0.7); background: rgba(245,158,11,0.08); }
  .cal-day.closed-day { border-color: rgba(129,140,248,0.55); background: rgba(99,102,241,0.12); }
  .cal-date { font-size: 0.84rem; font-weight: 800; text-align: center; margin-bottom: 8px; padding-bottom: 5px; border-bottom: 1px solid rgba(148,163,184,0.15); }
  .cal-closed-box {
    padding: 16px 6px; border-radius: 9px; text-align: center;
    background: rgba(99,102,241,0.18); border: 1px dashed rgba(129,140,248,0.5);
    color: #c7d2fe; font-size: 0.78rem; font-weight: 800;
  }
  .cal-closed-reason { font-size: 0.67rem; font-weight: 500; color: #a5b4fc; margin-top: 4px; word-break: break-word; }
  .cal-m-row {
    display: flex; justify-content: space-between; align-items: center; gap: 4px;
    padding: 3px 5px; border-radius: 6px; margin-bottom: 4px; font-size: 0.7rem;
  }
  .cal-m-row:last-child { margin-bottom: 0; }
  .chip-GO { background: rgba(245,158,11,0.22); border: 1px solid rgba(245,158,11,0.55); color: #fde68a; }
  .chip-PLAY { background: rgba(16,185,129,0.20); border: 1px solid rgba(16,185,129,0.50); color: #6ee7b7; }
  .chip-CAUTION { background: rgba(234,179,8,0.12); border: 1px solid rgba(234,179,8,0.35); color: #fef08a; }
  .chip-SKIP { background: rgba(244,63,94,0.18); border: 1px solid rgba(244,63,94,0.48); color: #fda4af; }
  .chip-CLOSED { background: rgba(99,102,241,0.22); border: 1px solid rgba(129,140,248,0.5); color: #c7d2fe; }
  .cal-m-lbl { font-weight: 700; color: #e2e8f0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .cal-m-val { font-weight: 800; white-space: nowrap; }

  .bw-grid { display: grid; grid-template-columns: 1fr 1fr; gap: 16px; margin-top: 12px; }
  @media (max-width: 780px) { .bw-grid { grid-template-columns: 1fr; } }
  .bw-box { padding: 14px; border-radius: 12px; background: rgba(15,23,42,0.75); border: 1px solid var(--border); }
  .bw-box.best { border-color: rgba(16,185,129,0.4); }
  .bw-box.worst { border-color: rgba(244,63,94,0.4); }
  .bw-row { display: flex; justify-content: space-between; align-items: center; padding: 6px 0; border-bottom: 1px solid rgba(148,163,184,0.1); font-size: 0.82rem; gap: 8px; }
  .bw-row:last-child { border-bottom: none; }

  .grade-badge {
    display: inline-flex; align-items: center; justify-content: center;
    width: 46px; height: 46px; border-radius: 12px; font-size: 1.4rem; font-weight: 900; flex-shrink: 0;
  }
  .grade-S { background: linear-gradient(135deg, #f59e0b, #ef4444); color: #fff; }
  .grade-A { background: linear-gradient(135deg, #10b981, #059669); color: #fff; }
  .grade-B { background: linear-gradient(135deg, #3b82f6, #2563eb); color: #fff; }
  .grade-C { background: linear-gradient(135deg, #64748b, #475569); color: #fff; }

  .tabs { display: flex; flex-wrap: wrap; gap: 7px; margin-bottom: 14px; }
  .tab-btn {
    padding: 7px 12px; border-radius: 10px; font-size: 0.8rem; font-weight: 700;
    background: var(--surface-2); color: var(--muted); border: 1px solid var(--border); cursor: pointer;
  }
  .tab-btn.active { background: linear-gradient(135deg, rgba(245,158,11,0.22), rgba(56,189,248,0.18)); color: #fff; border-color: var(--gold); }

  .unit-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(340px, 1fr)); gap: 14px; }
  .unit-card { padding: 16px; border-radius: 14px; background: rgba(30, 41, 59, 0.65); border: 1px solid var(--border); }
  .unit-card.top-1 { border-color: rgba(245, 158, 11, 0.72); background: linear-gradient(135deg, rgba(245,158,11,0.12), rgba(30,41,59,0.75)); }
  .unit-head { display: flex; justify-content: space-between; align-items: center; gap: 10px; margin-bottom: 10px; }
  .unit-no-wrap { display: flex; align-items: center; gap: 10px; }
  .unit-no { font-size: 1.5rem; font-weight: 900; }
  .unit-score { text-align: right; }
  .unit-score b { font-size: 1.28rem; }

  .tag { display: inline-block; font-size: 0.7rem; padding: 2px 7px; border-radius: 6px; font-weight: 700; background: rgba(148,163,184,0.16); color: #cbd5e1; margin-right: 4px; margin-top: 2px; }
  .tag-gold { background: rgba(245,158,11,0.22); color: #fbbf24; border: 1px solid rgba(245,158,11,0.45); }
  .tag-violet { background: rgba(167,139,250,0.22); color: #ddd6fe; border: 1px solid rgba(167,139,250,0.45); }
  .tag-closed { background: rgba(99,102,241,0.24); color: #c7d2fe; border: 1px solid rgba(129,140,248,0.5); }
  .tag-hana { background: rgba(244,63,94,0.18); color: #fda4af; border: 1px solid rgba(244,63,94,0.4); }
  .tag-jug { background: rgba(167,139,250,0.18); color: #ddd6fe; border: 1px solid rgba(167,139,250,0.4); }

  .reason-list { list-style: none; display: flex; flex-direction: column; gap: 4px; margin: 8px 0 8px; }
  .reason-list li { font-size: 0.78rem; color: #e2e8f0; padding-left: 12px; position: relative; }
  .reason-list li::before { content: "▸"; position: absolute; left: 0; color: var(--gold); }

  .spark-row { display: grid; grid-template-columns: repeat(5, 1fr); gap: 6px; margin-top: 8px; }
  .spark-cell { background: rgba(15,23,42,0.85); border-radius: 8px; padding: 6px 4px; text-align: center; border: 1px solid rgba(148,163,184,0.12); }
  .spark-cell.high { border-color: rgba(245,158,11,0.55); }
  .spark-cell.hidden-v { border-color: rgba(167,139,250,0.75); background: rgba(167,139,250,0.12); }
  .spark-d { font-size: 0.67rem; color: var(--muted); }
  .spark-v { font-size: 0.77rem; font-weight: 800; }
  .pos { color: #34d399; font-weight: 700; }
  .neg-red { color: #fb7185; font-weight: 700; }
  .neg { color: var(--muted); }

  .island-row-wrap { margin-top: 12px; }
  .island-row-title { font-size: 0.76rem; color: var(--accent); font-weight: 700; margin-bottom: 6px; }
  .island-row { display: grid; grid-template-columns: repeat(auto-fit, minmax(92px, 1fr)); gap: 7px; }
  .island-cell { padding: 8px 5px; border-radius: 10px; text-align: center; background: rgba(30,41,59,0.55); border: 1px solid var(--border); }
  .island-cell.grade-S-box { border-color: #f59e0b; background: rgba(245,158,11,0.17); }
  .island-cell.grade-A-box { border-color: #10b981; background: rgba(16,185,129,0.13); }
  .island-cell.grade-B-box { border-color: #38bdf8; background: rgba(56,189,248,0.08); }
  .island-no { font-size: 0.96rem; font-weight: 900; }
  .island-sc { font-size: 0.72rem; color: #e2e8f0; }
  .island-diff { font-size: 0.69rem; margin-top: 2px; }

  .two-col { display: grid; grid-template-columns: 1.25fr 1fr; gap: 20px; }
  .two-col > * { min-width: 0; }
  @media (max-width: 960px) { .two-col { grid-template-columns: 1fr; } }

  .bar-row { display: grid; grid-template-columns: 170px 1fr 52px; gap: 10px; align-items: center; margin-bottom: 8px; font-size: 0.81rem; }
  .bar-track { height: 12px; background: rgba(148,163,184,0.15); border-radius: 6px; overflow: hidden; }
  .bar-inner { height: 100%; border-radius: 6px; background: linear-gradient(90deg, #8b5cf6, #38bdf8); }
  .bar-inner.hot { background: linear-gradient(90deg, #f59e0b, #ef4444); }

  .insight-box { padding: 12px 14px; border-radius: 10px; background: rgba(167,139,250,0.11); border: 1px solid rgba(167,139,250,0.32); font-size: 0.85rem; color: #e2e8f0; margin-bottom: 14px; }
  .caution-box { padding: 10px 12px; border-radius: 10px; background: rgba(244,63,94,0.1); border: 1px solid rgba(244,63,94,0.3); font-size: 0.81rem; color: #fecdd3; margin-top: 14px; }

  .x-post { padding: 11px; border-radius: 11px; background: rgba(30,41,59,0.55); border: 1px solid var(--border); margin-bottom: 9px; }
  .x-post.urajima { border-left: 3px solid var(--gold); background: rgba(245,158,11,0.08); }
  .x-post.analyst { border-left: 3px solid var(--accent); background: rgba(56,189,248,0.07); }
  .x-post.line-msg { border-left: 3px solid var(--emerald); background: rgba(16,185,129,0.08); }
  .x-meta { display: flex; justify-content: space-between; font-size: 0.74rem; color: var(--muted); margin-bottom: 4px; gap: 6px; }
  .x-body { font-size: 0.82rem; color: #e2e8f0; white-space: pre-wrap; word-break: break-word; }

  table { width: 100%; border-collapse: collapse; font-size: 0.8rem; }
  th, td { padding: 8px 7px; border-bottom: 1px solid var(--border); text-align: left; }
  th { color: var(--muted); font-weight: 600; font-size: 0.74rem; position: sticky; top: 0; background: var(--surface); }
  .table-wrap { max-height: 360px; overflow-y: auto; border-radius: 10px; }
  tr.focus-row { background: rgba(245, 158, 11, 0.08); }
  tr.closed-row { background: rgba(99, 102, 241, 0.11); color: #c7d2fe; }
  a.inline-link { color: var(--accent); text-decoration: none; }
  footer { margin-top: 24px; text-align: center; color: var(--muted); font-size: 0.78rem; }

  .cloud-drawer {
    background: rgba(15, 23, 42, 0.85);
    border: 1px solid rgba(56, 189, 248, 0.32);
    border-radius: 14px;
    padding: 12px 16px;
    margin-bottom: 16px;
  }
  .cloud-drawer summary {
    cursor: pointer; font-weight: 800; font-size: 0.88rem; color: #e0f2fe;
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 8px;
    list-style: none;
  }
  .cloud-drawer summary::-webkit-details-marker { display: none; }
  .cloud-body { margin-top: 12px; padding-top: 12px; border-top: 1px solid var(--border); display: flex; flex-direction: column; gap: 10px; }
  .cloud-actions { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; }
  .cloud-textarea {
    width: 100%; min-height: 76px; padding: 10px 12px; border-radius: 10px;
    background: #0b1220; border: 1px solid rgba(148,163,184,0.28); color: var(--text);
    font-size: 0.85rem; font-family: inherit; resize: vertical;
  }
  .cloud-status {
    font-size: 0.8rem; padding: 8px 11px; border-radius: 9px;
    background: rgba(30, 41, 59, 0.7); border: 1px solid var(--border); color: #cbd5e1;
  }
  .btn-emerald { background: linear-gradient(135deg, #059669, #10b981); border-color: transparent; color: #fff; cursor: pointer; }
  .btn-gold { background: linear-gradient(135deg, #d97706, #f59e0b); border-color: transparent; color: #fff; cursor: pointer; }
  .btn:disabled { opacity: 0.55; cursor: not-allowed; }

  .freshness-bar {
    background: rgba(15, 23, 42, 0.88);
    border: 1px solid var(--border);
    border-radius: 14px;
    padding: 12px 14px;
    margin-bottom: 14px;
  }
  .fresh-head {
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 6px;
    font-size: 0.8rem; font-weight: 800; color: #e2e8f0; margin-bottom: 8px;
  }
  .fresh-grid {
    display: grid; grid-template-columns: repeat(auto-fit, minmax(210px, 1fr)); gap: 8px;
  }
  .fresh-item {
    background: rgba(30, 41, 59, 0.6); border: 1px solid var(--border);
    border-radius: 10px; padding: 7px 10px; font-size: 0.76rem;
  }
  .fresh-item.ok { border-color: rgba(16, 185, 129, 0.45); }
  .fresh-item.warn { border-color: rgba(245, 158, 11, 0.55); background: rgba(245, 158, 11, 0.08); }
  .fresh-item.closed { border-color: rgba(129, 140, 248, 0.55); background: rgba(99, 102, 241, 0.12); }
  .fresh-lbl { color: var(--muted); font-size: 0.69rem; }
  .fresh-val { font-weight: 800; margin-top: 2px; color: #f8fafc; line-height: 1.45; }
  .fresh-banner {
    margin-top: 9px; padding: 8px 11px; border-radius: 9px;
    background: rgba(245, 158, 11, 0.14); border: 1px solid rgba(245, 158, 11, 0.5);
    color: #fde68a; font-size: 0.78rem; font-weight: 700;
  }
  .fresh-banner.closed-info {
    background: rgba(99, 102, 241, 0.16); border-color: rgba(129, 140, 248, 0.5);
    color: #e0e7ff;
  }
  .closed-pill-row {
    margin-top: 8px; display: flex; flex-wrap: wrap; gap: 6px; align-items: center;
    font-size: 0.73rem; color: var(--muted);
  }
  .cloud-input {
    padding: 8px 10px; border-radius: 9px;
    background: #0b1220; border: 1px solid rgba(148,163,184,0.28); color: var(--text);
    font-size: 0.83rem; font-family: inherit;
  }
  .btn-indigo { background: linear-gradient(135deg, #4f46e5, #6366f1); border-color: transparent; color: #fff; cursor: pointer; }

  .ai-chat-card {
    border-color: rgba(129, 140, 248, 0.42);
    background: linear-gradient(180deg, rgba(23, 37, 84, 0.52), rgba(17, 24, 39, 0.94));
  }
  .ai-quick-row { display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 12px; }
  .ai-quick-btn {
    padding: 6px 11px; border-radius: 999px; font-size: 0.75rem; font-weight: 700;
    background: rgba(99, 102, 241, 0.16); color: #e0e7ff; border: 1px solid rgba(129, 140, 248, 0.4);
    cursor: pointer; text-align: left; transition: background .15s ease;
  }
  .ai-quick-btn:hover { background: rgba(99, 102, 241, 0.32); }
  .ai-chat-log {
    display: flex; flex-direction: column; gap: 10px;
    max-height: 440px; overflow-y: auto; padding: 12px;
    border-radius: 12px; background: rgba(9, 14, 26, 0.78); border: 1px solid var(--border);
    margin-bottom: 10px;
  }
  .ai-chat-empty { color: var(--muted); font-size: 0.8rem; text-align: center; padding: 18px 8px; }
  .ai-msg { display: flex; flex-direction: column; gap: 4px; max-width: 92%; }
  .ai-msg.user { align-self: flex-end; }
  .ai-msg.assistant { align-self: flex-start; width: 100%; max-width: 100%; }
  .ai-bubble {
    padding: 10px 13px; border-radius: 12px; font-size: 0.83rem; line-height: 1.58;
    white-space: pre-wrap; word-break: break-word;
  }
  .ai-msg.user .ai-bubble {
    background: linear-gradient(135deg, #0284c7, #2563eb); color: #fff;
    border-bottom-right-radius: 4px;
  }
  .ai-msg.assistant .ai-bubble {
    background: rgba(30, 41, 59, 0.86); border: 1px solid rgba(129, 140, 248, 0.32);
    color: #f1f5f9; border-bottom-left-radius: 4px;
  }
  .ai-msg-meta {
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center; gap: 6px;
    font-size: 0.7rem; color: var(--muted); padding: 0 2px;
  }
  .ai-pin-btn {
    padding: 4px 9px; border-radius: 7px; font-size: 0.72rem; font-weight: 700;
    background: rgba(245, 158, 11, 0.16); color: #fde68a; border: 1px solid rgba(245, 158, 11, 0.45);
    cursor: pointer;
  }
  .ai-pin-btn:hover { background: rgba(245, 158, 11, 0.3); }
  .ai-pin-btn:disabled { opacity: 0.6; cursor: default; }
  .ai-compose { display: flex; gap: 8px; align-items: flex-end; }
  .ai-compose textarea {
    flex: 1; min-height: 46px; max-height: 130px; padding: 10px 12px; border-radius: 11px;
    background: #0b1220; border: 1px solid rgba(129, 140, 248, 0.4); color: var(--text);
    font-size: 0.85rem; font-family: inherit; resize: vertical;
  }
  .ai-notes-box {
    margin-top: 12px; padding-top: 10px; border-top: 1px solid var(--border);
  }
  .ai-note-item {
    padding: 7px 10px; border-radius: 9px; margin-bottom: 6px;
    background: rgba(30, 41, 59, 0.55); border-left: 3px solid var(--gold);
    font-size: 0.77rem; color: #e2e8f0;
  }
  .ai-note-meta { font-size: 0.68rem; color: var(--muted); margin-bottom: 2px; }
  .qtag-row { display: flex; flex-wrap: wrap; gap: 6px; margin-bottom: 7px; }
  .qtag-btn {
    padding: 4px 9px; border-radius: 999px; font-size: 0.72rem; font-weight: 700;
    background: rgba(56, 189, 248, 0.14); color: #bae6fd; border: 1px solid rgba(56, 189, 248, 0.35);
    cursor: pointer;
  }
  .qtag-btn:hover { background: rgba(56, 189, 248, 0.28); }
  .prob-grid {
    display: grid; grid-template-columns: repeat(4, 1fr); gap: 6px; margin: 8px 0 6px;
  }
  .prob-cell {
    background: rgba(15, 23, 42, 0.72); border: 1px solid var(--border);
    border-radius: 8px; padding: 5px 6px; text-align: center;
  }
  .prob-cell.rb-hi { border-color: rgba(245, 158, 11, 0.65); background: rgba(245, 158, 11, 0.12); }
  .prob-cell.k-hi { border-color: rgba(167, 139, 250, 0.65); background: rgba(167, 139, 250, 0.12); }
  .prob-lbl { font-size: 0.65rem; color: var(--muted); }
  .prob-val { font-size: 0.82rem; font-weight: 800; color: #f8fafc; margin-top: 1px; }
  .mini-chart-wrap {
    margin-top: 7px; padding: 6px 8px; border-radius: 9px;
    background: rgba(15, 23, 42, 0.65); border: 1px solid var(--border);
  }
  .mini-chart-hdr {
    display: flex; justify-content: space-between; font-size: 0.68rem; color: var(--muted); margin-bottom: 3px;
  }
  .dip-meter {
    padding: 10px 12px; border-radius: 11px; margin-bottom: 12px;
    background: rgba(16, 185, 129, 0.1); border: 1px solid rgba(16, 185, 129, 0.35);
    font-size: 0.8rem;
  }
  .dip-meter.warn { background: rgba(245, 158, 11, 0.12); border-color: rgba(245, 158, 11, 0.45); }
  .checklist-box { display: grid; gap: 7px; margin-bottom: 14px; }
  .check-item {
    padding: 9px 11px; border-radius: 10px;
    background: rgba(15, 23, 42, 0.65); border: 1px solid var(--border);
    border-left: 3px solid var(--accent); font-size: 0.79rem;
  }
  .check-item.p-hot { border-left-color: #f59e0b; }
  .check-item.p-warn { border-left-color: #f43f5e; }
  .check-item.p-req { border-left-color: #10b981; }
  .check-title { font-weight: 800; color: #f8fafc; margin-bottom: 2px; }
  .check-detail { color: var(--muted); font-size: 0.75rem; }

  .local-alert {
    display: none; align-items: center; justify-content: space-between; flex-wrap: wrap; gap: 10px;
    padding: 11px 14px; border-radius: 12px; margin-bottom: 14px;
    background: rgba(244, 63, 94, 0.14); border: 1px solid rgba(244, 63, 94, 0.45);
    color: #fecdd3; font-size: 0.82rem; font-weight: 700;
  }
  .data-sub-section { margin-top: 20px; padding-top: 16px; border-top: 1px solid var(--border); }
  .data-sub-head {
    display: flex; flex-wrap: wrap; justify-content: space-between; align-items: center;
    gap: 8px; margin-bottom: 10px;
  }
  .sub-tab-row { display: flex; flex-wrap: wrap; gap: 6px; align-items: center; }
  .sub-tab-btn {
    padding: 6px 11px; border-radius: 8px; font-size: 0.76rem; font-weight: 700;
    background: var(--surface-2); color: var(--muted); border: 1px solid var(--border); cursor: pointer;
  }
  .sub-tab-btn.active { background: rgba(56, 189, 248, 0.2); color: #fff; border-color: var(--accent); }
  .wide-table-wrap {
    overflow-x: auto; max-height: 520px; overflow-y: auto;
    border: 1px solid var(--border); border-radius: 11px; background: rgba(15, 23, 42, 0.65);
  }
  .wide-table { width: 100%; border-collapse: separate; border-spacing: 0; font-size: 0.76rem; white-space: nowrap; }
  .wide-table th {
    position: sticky; top: 0; z-index: 3; background: #0f172a; color: #cbd5e1;
    padding: 8px 9px; border-bottom: 1px solid rgba(148,163,184,0.28); text-align: right; font-weight: 800;
  }
  .wide-table th.sortable { cursor: pointer; user-select: none; }
  .wide-table th.sortable:hover { color: #38bdf8; }
  .wide-table th.col-sticky, .wide-table td.col-sticky {
    position: sticky; left: 0; z-index: 2; background: #0f172a; text-align: left;
    border-right: 1px solid rgba(148,163,184,0.22);
  }
  .wide-table th.col-sticky { z-index: 4; }
  .wide-table td {
    padding: 6px 9px; border-bottom: 1px solid rgba(148,163,184,0.1); text-align: right;
  }
  .wide-table tbody tr:hover td { background: rgba(56,189,248,0.08); }
  .wide-table tbody tr:hover td.col-sticky { background: #162238; }
  .mx-hi { background: rgba(245, 158, 11, 0.22) !important; color: #fde68a; font-weight: 800; }
  .mx-pos { background: rgba(16, 185, 129, 0.14) !important; color: #6ee7b7; font-weight: 700; }
  .mx-neg { background: rgba(244, 63, 94, 0.10) !important; color: #fda4af; }
  .mx-big-neg { background: rgba(244, 63, 94, 0.22) !important; color: #fecdd3; font-weight: 700; }
  .mini-tag {
    display: inline-block; padding: 1px 6px; border-radius: 5px; font-size: 0.68rem; font-weight: 800; margin-left: 2px;
  }
  .mt-hi { background: rgba(245,158,11,0.24); color: #fde68a; border: 1px solid rgba(245,158,11,0.45); }
  .mt-hv { background: rgba(167,139,250,0.24); color: #ddd6fe; border: 1px solid rgba(167,139,250,0.45); }
  .mt-tr { background: rgba(244,63,94,0.2); color: #fda4af; border: 1px solid rgba(244,63,94,0.45); }
  .mt-rk { background: rgba(56,189,248,0.2); color: #7dd3fc; border: 1px solid rgba(56,189,248,0.4); }

  button, .btn, .tab-btn, .sub-tab-btn, .cat-btn, .vm-card, summary, select, .sortable, .ai-quick-btn, .ai-pin-btn, .qtag-btn {
    touch-action: manipulation;
    -webkit-tap-highlight-color: rgba(56, 189, 248, 0.25);
  }
  .btn:active, .tab-btn:active, .sub-tab-btn:active, .cat-btn:active, .ai-quick-btn:active, .qtag-btn:active {
    transform: scale(0.97);
    opacity: 0.9;
  }
  .cloud-status {
    transition: background .15s ease, border-color .15s ease, color .15s ease;
    line-height: 1.5;
    word-break: break-word;
  }
  .cloud-status.st-loading {
    background: rgba(14, 165, 233, 0.16);
    border-color: rgba(56, 189, 248, 0.55);
    color: #e0f2fe;
    font-weight: 700;
  }
  .cloud-status.st-ok {
    background: rgba(16, 185, 129, 0.16);
    border-color: rgba(16, 185, 129, 0.55);
    color: #a7f3d0;
    font-weight: 700;
  }
  .cloud-status.st-warn {
    background: rgba(245, 158, 11, 0.16);
    border-color: rgba(245, 158, 11, 0.55);
    color: #fde68a;
    font-weight: 700;
  }
  .cloud-status.st-err {
    background: rgba(244, 63, 94, 0.18);
    border-color: rgba(244, 63, 94, 0.65);
    color: #fecdd3;
    font-weight: 700;
  }
  .period-sel {
    padding: 6px 10px; border-radius: 9px; font-size: 0.8rem; font-weight: 700;
    background: #0f172a; color: var(--text); border: 1px solid rgba(56, 189, 248, 0.45);
    cursor: pointer;
  }
  .toast-banner {
    position: fixed;
    left: 50%;
    bottom: calc(16px + env(safe-area-inset-bottom, 0px));
    transform: translate(-50%, 16px);
    z-index: 9999;
    max-width: min(92vw, 520px);
    padding: 11px 16px;
    border-radius: 12px;
    font-size: 0.84rem;
    font-weight: 800;
    line-height: 1.45;
    box-shadow: 0 12px 32px rgba(0, 0, 0, 0.55);
    background: rgba(15, 23, 42, 0.96);
    border: 1px solid rgba(56, 189, 248, 0.6);
    color: #f8fafc;
    opacity: 0;
    pointer-events: none;
    transition: opacity .2s ease, transform .2s ease;
    word-break: break-word;
  }
  .toast-banner.show { opacity: 1; transform: translate(-50%, 0); pointer-events: auto; }
  .toast-banner.t-ok { border-color: rgba(16, 185, 129, 0.75); color: #a7f3d0; }
  .toast-banner.t-err { border-color: rgba(244, 63, 94, 0.8); color: #fecdd3; }
  .toast-banner.t-warn { border-color: rgba(245, 158, 11, 0.75); color: #fde68a; }
  .btn-xs { padding: 5px 10px; font-size: 0.74rem; border-radius: 8px; }

  @media (max-width: 640px) {
    .prob-grid { grid-template-columns: repeat(2, 1fr); }
    body { padding: 14px 10px 64px; }
    header { gap: 10px; margin-bottom: 12px; padding-bottom: 12px; }
    .card { padding: 14px 12px; border-radius: 14px; margin-bottom: 14px; }
    .vm-card { padding: 14px; }
    .vm-score { font-size: 1.5rem; }
    .unit-grid { grid-template-columns: 1fr; }
    .unit-card { padding: 13px; }
    .unit-no { font-size: 1.32rem; }
    .tab-btn { padding: 7px 10px; font-size: 0.78rem; }
    .cal-7d { display: flex; overflow-x: auto; gap: 8px; padding-bottom: 6px; scroll-snap-type: x proximity; }
    .cal-day { min-width: 170px; flex: 0 0 auto; scroll-snap-align: start; }
    .island-row { grid-template-columns: repeat(auto-fill, minmax(84px, 1fr)); gap: 6px; }
    .bar-row { grid-template-columns: 132px 1fr 44px; gap: 6px; font-size: 0.75rem; }
    .table-wrap { max-width: 100%; overflow-x: auto; -webkit-overflow-scrolling: touch; }
    table { min-width: 440px; font-size: 0.76rem; }
    input, textarea, select { font-size: 16px !important; }
  }
</style>
</head>
<body>
<div class="container">
  <header>
    <div class="title-wrap">
      <h1>
        🌺 #{STORE_NAME} 勝負日判定＆台番号予想
        <span class="pill" id="target-date-pill"></span>
        <span class="pill pill-green" id="era-days-pill">#{ERA_SHORT}〜実測</span>
        <span class="pill pill-gold" id="focus-count-pill">ハナハナ・ジャグラー自動抽出</span>
      </h1>
      <div class="meta-line" id="meta-line"></div>
    </div>
    <div class="links" id="header-links"></div>
  </header>

  <!-- LOCAL ENVIRONMENT WARNING BANNER -->
  <div class="local-alert" id="local-alert-banner">
    <span>⚠️ 現在ローカル版（127.0.0.1）を表示中です。スマホと同じ最新データを見るには Cloudflare Pages 公開URL を開いてください。</span>
    <a class="btn btn-primary" href="#{CF_URL}/" target="_blank" rel="noopener">🌐 Cloudflare Pages最新版を開く↗</a>
  </div>

  <!-- DATA FRESHNESS STATUS BAR -->
  <section class="freshness-bar" id="freshness-bar"></section>

  <!-- SMARTPHONE CLOUD UPDATE, LINE & X INPUT DRAWER -->
  <details class="cloud-drawer" id="cloud-drawer">
    <summary>
      <span>📱 スマホからデータ更新・参考X（@bugten_maruhan / @nasp_kyk）＆LINE反映</span>
      <span style="font-size:0.75rem;color:var(--accent);" id="cloud-summary-badge">タップして開く ▾</span>
    </summary>
    <div class="cloud-body">
      <div style="font-size:0.78rem;color:var(--muted);">
        下のボタンからクラウド上でみんレポ最新データ取得（ハナハナ・ジャグラー全機種自動抽出）→ 再学習＆予想 → この画面の自動更新を実行できます（約60〜120秒）。
      </div>
      <div class="cloud-actions">
        <button type="button" class="btn btn-primary" id="btn-cloud-update">🔄 今すぐ最新データへ更新</button>
        <button type="button" class="btn" id="btn-cloud-status">📡 更新状況を確認</button>
        <a class="btn" href="/_auth/logout" id="btn-logout" style="display:none;">🔒 ログアウト</a>
      </div>
      <div class="cloud-status" id="cloud-status-box" role="status" aria-live="polite">待機中（毎日朝7:15 JSTにクラウドで自動更新されます）</div>
      <div>
        <div class="label" style="margin-bottom:5px;">💬 公式LINE配信・店舗案内を反映して再予想（専用LINEボットへの転送でも自動反映できます）</div>
        <div class="qtag-row">
          <button type="button" class="qtag-btn" data-qtag="【ハナハナ推し】">🌺 ハナハナ</button>
          <button type="button" class="qtag-btn" data-qtag="【ジャグラー推し】">🤡 ジャグラー</button>
          <button type="button" class="qtag-btn" data-qtag="【全身全霊・7の日】">🔥 全身全霊/7の日</button>
          <button type="button" class="qtag-btn" data-qtag="【白軍手・相撲・4の日】">✋ 白軍手/4の日</button>
          <button type="button" class="qtag-btn" data-qtag="【5の日・ジャグラー並び】">⚡ 5の日ジャグ</button>
          <button type="button" class="qtag-btn" data-qtag="【円島・並び注目】">⭕ 円島/並び</button>
          <button type="button" class="qtag-btn" data-qtag="【新台入替・大型設備変更】">🔄 新台/設備変更</button>
        </div>
        <textarea class="cloud-textarea" id="line-input-text" placeholder="例：明日12月17日(木) 新台入替朝9時開店！ニューキングハナハナ増台！（上のタグボタンで簡易追記もできます）"></textarea>
        <div class="cloud-actions" style="margin-top:8px;">
          <button type="button" class="btn btn-emerald" id="btn-line-submit">💬 公式LINEを反映して更新</button>
        </div>
      </div>
      <div style="border-top:1px solid var(--border);padding-top:10px;">
        <div class="label" style="margin-bottom:5px;">𝕏 参考X（@bugten_maruhan ナスノ店長 ／ @nasp_kyk ナスP考察）の最新投稿を貼り付けて反映</div>
        <textarea class="cloud-textarea" id="x-input-text" placeholder="例：ナスノ店長(@bugten_maruhan) 全身全霊で準備中！白軍手装着！ハナハナ・マイジャグ注目！（Xからコピーして貼り付け）"></textarea>
        <div class="cloud-actions" style="margin-top:8px;">
          <button type="button" class="btn btn-gold" id="btn-x-submit">𝕏 参考Xを反映して更新</button>
        </div>
      </div>
      <div style="border-top:1px solid var(--border);padding-top:10px;">
        <div class="label" style="margin-bottom:5px;">🛌 店休日を手動登録（LINE Botへ「店休日: 2026-12-16」または「店休日: 12/16」送信でも即登録可）</div>
        <div class="cloud-actions">
          <input type="date" class="cloud-input" id="closed-date-input">
          <input type="text" class="cloud-input" id="closed-reason-input" placeholder="理由（任意：新台入替準備・大型設備変更など）" style="flex:1;min-width:160px;">
          <button type="button" class="btn btn-indigo" id="btn-closed-submit">🛌 店休日を登録</button>
        </div>
      </div>
    </div>
  </details>

  <!-- TODAY PER-MACHINE GO / PLAY / CAUTION / SKIP CARDS -->
  <section id="verdict-banner"></section>

  <!-- 7-DAY PER-MACHINE FORECAST + BEST vs WORST -->
  <section class="card">
    <h2>
      <span>📅 向こう7日間の機種別 勝負度予報 ＆ 勝負すべき日 vs ダメな日</span>
      <span style="font-size:0.76rem;color:var(--muted);">GO=68+ / PLAY=54+ / CAUTION=42+ / SKIP&lt;42（カテゴリフィルタ連動）</span>
    </h2>
    <div class="cal-7d" id="cal-7d"></div>
    <div style="margin-top:18px;">
      <div class="tabs" id="exp-tabs"></div>
      <div id="bw-grid"></div>
    </div>
  </section>

  <!-- AI STRATEGY MEETING / DISCUSSION CHAT -->
  <section class="card ai-chat-card" id="ai-chat-card">
    <h2>
      <span>🤖 AI作戦会議・考察チャット（最新データ＋@bugten_maruhan/@nasp_kyk＋店休日＋保存メモ連動）</span>
      <span style="display:flex;gap:8px;align-items:center;">
        <span style="font-size:0.73rem;color:#c7d2fe;">LINE Botでも「？質問」「相談：〜」「メモ：〜」対応</span>
        <button type="button" class="sub-tab-btn" id="btn-ai-clear">🗑️ 会話クリア</button>
      </span>
    </h2>
    <div class="ai-quick-row">
      <button type="button" class="ai-quick-btn" data-ai-q="明日のハナハナ系とジャグラー系、それぞれの最優先狙い台と根拠は？">🎯 明日の最優先の狙い台と根拠は？</button>
      <button type="button" class="ai-quick-btn" data-ai-q="ナスノ店長(@bugten_maruhan)とナスP(@nasp_kyk)のX投稿から読める仕掛けは？">🍆 ナスノ店長・ナスPのX示唆から読める仕掛けは？</button>
      <button type="button" class="ai-quick-btn" data-ai-q="キングハナハナとニューキングV、マイジャグ系で据え置きと上げ狙いの優先度は？">⚖️ 据え置きと上げ狙いの優先度は？</button>
      <button type="button" class="ai-quick-btn" data-ai-q="店休明け・7の日・5の日・4の日を踏まえた今週の攻め方は？">🛌 今週のイベント日・店休明けの攻め方は？</button>
      <button type="button" class="ai-quick-btn" data-ai-q="BIG先行フェイクや低稼働放置の罠台を避けるチェックポイントは？">⚠️ ハズレ・罠台を避けるチェックポイントは？</button>
    </div>
    <div class="ai-chat-log" id="ai-chat-log"></div>
    <div class="ai-compose">
      <textarea id="ai-chat-input" placeholder="仮説や質問を入力（例：キングハナハナでREG優秀不発の台は？／マイジャグVIとVどっちを優先すべき？）"></textarea>
      <button type="button" class="btn btn-indigo" id="btn-ai-send" style="height:46px;white-space:nowrap;">送信 ▶</button>
    </div>
    <div class="cloud-status" id="ai-chat-status" style="margin-top:8px;">待機中（会話ログはこのブラウザに自動保存されます）</div>
    <div class="ai-notes-box">
      <div style="display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:8px;margin-bottom:8px;">
        <div class="label" style="margin:0;">📌 クラウド保存済みの考察・ホール状況メモ（次回予想＆AI回答に自動反映）</div>
        <span style="font-size:0.72rem;color:var(--muted);" id="ai-notes-count"></span>
      </div>
      <div class="cloud-actions" style="margin-bottom:8px;">
        <input type="text" class="cloud-input" id="direct-note-input" placeholder="自分の現場メモを直接クラウド保存（例：キンハナ円島が昨日ベース高めだった）" style="flex:1;min-width:200px;">
        <button type="button" class="btn btn-gold" id="btn-direct-note-save">📌 メモをクラウド保存</button>
      </div>
      <div id="ai-notes-list"></div>
    </div>
  </section>

  <!-- UNIT-LEVEL PREDICTIONS & ISLAND MAP -->
  <section class="card">
    <h2>
      <span>🎯 本日の狙い台番号ランキング ＆ 台番ヒートマップ</span>
      <span style="font-size:0.76rem;color:var(--muted);" id="koyaku-model-header">機種別小役逆算モデル（8枚ベル／9枚ベル／8枚ブドウ）自動適用</span>
    </h2>
    <div class="tabs" id="machine-tabs"></div>
    <div id="active-machine-panel"></div>
  </section>

  <section class="two-col">
    <div class="card">
      <h2>
        <span>🧠 自動学習・答え合わせ精度ログ（#{ERA_SHORT}〜）</span>
        <span style="font-size:0.75rem;color:#c4b5fd;">均等初期重みから実データで自動最適化</span>
      </h2>
      <div id="learning-panel"></div>
    </div>

    <div class="card">
      <h2>
        <span>🍆 ナスノ店長＆ナスP X ＆ 公式LINE 相関・最新配信ログ</span>
        <span style="font-size:0.74rem;color:var(--gold);" id="sig-machine-label"></span>
      </h2>
      <div id="x-sig-panel"></div>
      <div class="tabs" id="feed-tabs" style="margin-top:12px;margin-bottom:8px;"></div>
      <div id="x-posts-list"></div>
    </div>
  </section>

  <section class="card">
    <h2>
      <span>📊 #{STORE_NAME} ホール実績（みんレポ #{ERA_SHORT}〜）</span>
      <span style="display:flex;flex-wrap:wrap;gap:6px;align-items:center;">
        <select class="period-sel" id="hall-period-sel" aria-label="ホール実績の表示期間"></select>
        <button type="button" class="sub-tab-btn" id="btn-hall-focus-only">★ピックアップ日のみ</button>
        <span style="font-size:0.74rem;color:var(--muted);" id="hall-count-badge"></span>
      </span>
    </h2>
    <div class="table-wrap" style="max-height:460px;">
      <table>
        <thead>
          <tr><th>日付</th><th>総差枚</th><th>平均差枚</th><th>平均G</th><th>ピックアップ機種・末尾</th><th>詳細</th></tr>
        </thead>
        <tbody id="history-tbody"></tbody>
      </table>
    </div>
  </section>

  <footer>
    ※ 本ダッシュボードは #{STORE_NAME} のみんレポ・参考X（#{X_ACCOUNT_LABEL}）・公式LINE実測データをもとにした統計的参考情報であり、勝敗を保証するものではありません。
  </footer>
</div>

<div class="toast-banner" id="toast-banner" role="status" aria-live="polite"></div>

<script>
const DATA = #{embedded_json};
const UA = DATA.unit_analysis || { machines: {}, all_evaluations: [] };
const DE = DATA.day_expectation || {};
const BY_M = DE.by_machine || {};
const META = DATA.machine_meta || {};
const ERA_SHORT = DATA.era_short || '#{ERA_SHORT}';
const STORE_NAME = DATA.store_name || '#{STORE_NAME}';
const MACHINE_ORDER = (DATA.focus_machine_names && DATA.focus_machine_names.length)
  ? DATA.focus_machine_names
  : (Object.keys(UA.machines || {}).length ? Object.keys(UA.machines) : (DATA.top_machines || []).map(m => m.machine_name));

function SHORT_NAME(m) {
  return (UA.machines[m] && UA.machines[m].short_name)
    || (META[m] && META[m].short_name)
    || (BY_M[m] && BY_M[m].short_name)
    || m;
}
function MACHINE_CAT(m) {
  const c = String((UA.machines[m] && UA.machines[m].category)
    || (META[m] && META[m].category)
    || (BY_M[m] && BY_M[m].category)
    || '');
  if (c.includes('ハナハナ') || String(m).includes('ハナハナ')) return 'ハナハナ系';
  if (c.includes('ジャグラー') || String(m).includes('ジャグラー')) return 'ジャグラー系';
  return c || 'その他';
}
function K_GOOD_TH(m) {
  const v = (UA.machines[m] && UA.machines[m].koyaku_good_th)
    || (META[m] && META[m].koyaku_good_th);
  if (v !== null && v !== undefined) return Number(v);
  return String(m).includes('ジャグラー') ? 5.82 : 7.15;
}
function RB_GOOD_TH(m) {
  const v = (UA.machines[m] && UA.machines[m].rb_good_th)
    || (META[m] && META[m].rb_good_th);
  if (v !== null && v !== undefined) return Number(v);
  return String(m).includes('ジャグラー') ? 285 : 370;
}
function FILTERED_MACHINES() {
  if (activeCategory === 'ALL') return MACHINE_ORDER;
  return MACHINE_ORDER.filter(m => MACHINE_CAT(m) === activeCategory);
}

let activeCategory = 'ALL';
let activeMachine = MACHINE_ORDER[0] || '';
let activeExpTab = MACHINE_ORDER[0] || 'ALL';
let activeFeedTab = 'X';
let matrixPeriod = 'recent35';
let evalPeriod = 'recent20';
let hallPeriod = 'recent30';
let hallFocusOnly = false;

const AVAILABLE_MONTHS = Array.isArray(UA.available_months) && UA.available_months.length
  ? UA.available_months
  : Array.from(new Set((DATA.recent_daily || []).map(d => String(d.date || '').slice(0, 7)).filter(Boolean)))
      .sort()
      .reverse()
      .map(m => ({ month: m, days: 0 }));

function fmtMonthLabel(ym) {
  const m = String(ym || '').match(/^(\\d{4})-(\\d{2})$/);
  return m ? `${m[1]}年${Number(m[2])}月` : String(ym || '');
}

const monthShardCache = {};
const monthShardPending = {};

let toastTimer = null;
function showToast(msg, type = 'info', durationMs = 4500) {
  const el = document.getElementById('toast-banner');
  if (!el) return;
  el.textContent = msg;
  el.className = 'toast-banner show' + (type === 'ok' ? ' t-ok' : (type === 'err' ? ' t-err' : (type === 'warn' ? ' t-warn' : '')));
  if (toastTimer) clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { el.classList.remove('show'); }, durationMs);
}

async function safeReadJson(resp) {
  const ct = (resp.headers.get('content-type') || '').toLowerCase();
  const raw = await resp.text().catch(() => '');
  let json = null;
  if (raw) {
    try { json = JSON.parse(raw); } catch {}
  }
  return { status: resp.status, ok: resp.ok, ct, raw, json };
}

async function loadMonthShard(ym) {
  if (!ym) return null;
  if (monthShardCache[ym]) return monthShardCache[ym];
  if (monthShardPending[ym]) return monthShardPending[ym];
  monthShardPending[ym] = (async () => {
    const resp = await fetch(`/data/months/${encodeURIComponent(ym)}.json`, {
      cache: 'no-store',
      credentials: 'same-origin'
    });
    const parsed = await safeReadJson(resp);
    if (parsed.status === 401) {
      throw new Error('AUTH_EXPIRED');
    }
    if (!parsed.ok || !parsed.json) {
      throw new Error(`HTTP ${parsed.status}`);
    }
    monthShardCache[ym] = parsed.json;
    return parsed.json;
  })();
  try {
    return await monthShardPending[ym];
  } finally {
    delete monthShardPending[ym];
  }
}

function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}
function fmtSigned(n) {
  if (n === null || n === undefined || n === '-') return '-';
  const num = Number(n);
  if (Number.isNaN(num)) return esc(n);
  return (num > 0 ? '+' : '') + num.toLocaleString('ja-JP');
}

document.getElementById('target-date-pill').textContent = `${DATA.target_date} (${DATA.target_dow})`;
const cov = DE.coverage || {};
document.getElementById('era-days-pill').textContent = `${ERA_SHORT}〜全${cov.era_hall_days || 0}日実測`;
const hanaCount = MACHINE_ORDER.filter(m => MACHINE_CAT(m) === 'ハナハナ系').length;
const jugCount = MACHINE_ORDER.filter(m => MACHINE_CAT(m) === 'ジャグラー系').length;
document.getElementById('focus-count-pill').textContent = `対象${MACHINE_ORDER.length}機種（🌺${hanaCount} / 🤡${jugCount} 自動抽出）`;
document.getElementById('meta-line').textContent =
  `生成: ${DATA.generated_at} ／ ${ERA_SHORT}〜: 店舗${cov.era_hall_days || 0}日・台番${cov.era_unit_days || 0}日・参考X ${cov.era_x_posts || 0}件(店長${cov.era_manager_posts || 0}件)・公式LINE ${cov.era_line_messages || 0}件`;

const linksEl = document.getElementById('header-links');
linksEl.innerHTML += `<a class="btn btn-indigo" href="#ai-chat-card">🤖 AI作戦会議</a>`;
linksEl.innerHTML += `<a class="btn btn-gold" href="/history.html">📜 過去予想＆検証</a>`;
if (DATA.spreadsheet_url) {
  linksEl.innerHTML += `<a class="btn btn-primary" href="${esc(DATA.spreadsheet_url)}" target="_blank" rel="noopener">📗 Googleスプレッドシート</a>`;
}
linksEl.innerHTML += `<a class="btn" href="${esc(DATA.minrepo_tag_url)}" target="_blank" rel="noopener">📈 みんレポ一覧</a>`;
(DATA.x_accounts || []).forEach(acc => {
  if (acc && acc.url) {
    linksEl.innerHTML += `<a class="btn" href="${esc(acc.url)}" target="_blank" rel="noopener">𝕏 ${esc(acc.handle || acc.username)}</a>`;
  }
});

// 0. Data Freshness Status Bar
const CLOSED_DAYS = Array.isArray(DATA.closed_days) ? DATA.closed_days : ((UA.data_freshness && UA.data_freshness.closed_days) || DE.closed_days || []);
const CLOSED_MAP = {};
CLOSED_DAYS.forEach(c => { if (c && c.date) CLOSED_MAP[c.date] = c; });
const DOW_JP_JS = ['日', '月', '火', '水', '木', '金', '土'];
function dowOfDate(dateStr) {
  if (!dateStr || !/^\\d{4}-\\d{2}-\\d{2}$/.test(dateStr)) return '';
  const [y, m, d] = dateStr.split('-').map(Number);
  return DOW_JP_JS[new Date(Date.UTC(y, m - 1, d)).getUTCDay()] || '';
}

(function renderFreshnessBar() {
  const df = UA.data_freshness || {};
  const hallD = df.hall_latest_date || '-';
  const uMap = df.units_by_machine || {};
  const shortD = d => d ? d.slice(5).replace('-', '/') : '-';
  const lagging = MACHINE_ORDER.filter(m => !uMap[m] || (hallD !== '-' && uMap[m] < hallD));
  const syncedCount = MACHINE_ORDER.length - lagging.length;
  const allSynced = df.units_all_synced === true;
  const todayClosed = df.today_is_closed === true || Boolean(CLOSED_MAP[DATA.target_date]);
  const yesterdayClosed = df.yesterday_is_closed === true;
  const closedAfterHall = Array.isArray(df.recent_closed_days_after_hall) ? df.recent_closed_days_after_hall : [];

  const unitSummary = MACHINE_ORDER.map(m => {
    const d = uMap[m];
    const isLag = !d || (hallD !== '-' && d < hallD);
    return `<span style="${isLag ? 'color:#fbbf24;' : 'color:#34d399;'}">${esc(SHORT_NAME(m))}:${esc(d ? shortD(d) : '未')}</span>`;
  }).join(' / ');

  let headStatusText = allSynced ? `✅ 全${MACHINE_ORDER.length}機種・最新同期済` : `⚠️ 同期済 ${syncedCount}/${MACHINE_ORDER.length}機種`;
  let headStatusColor = allSynced ? '#34d399' : '#fbbf24';
  if (todayClosed && allSynced) {
    headStatusText = `🛌 本日(${shortD(DATA.target_date)})は店休日・営業日分同期済`;
    headStatusColor = '#a5b4fc';
  } else if (yesterdayClosed && allSynced) {
    headStatusText = `🛌 昨日(${shortD(df.yesterday_closed_date)})は店休日・最新営業日同期済`;
    headStatusColor = '#a5b4fc';
  }

  let closedBanner = '';
  if (todayClosed) {
    const reason = df.today_closed_reason || (CLOSED_MAP[DATA.target_date] && CLOSED_MAP[DATA.target_date].reason) || '店休日';
    closedBanner = `
      <div class="fresh-banner closed-info">
        🛌 店休日ステータス：本日 <b>${esc(DATA.target_date)}(${esc(DATA.target_dow)})</b> は【店休日】（${esc(reason)}）として登録されているため、営業およびみんレポのデータ更新はありません（欠損エラーではなく正常状態です）。
      </div>
    `;
  } else if (yesterdayClosed) {
    const yDate = df.yesterday_closed_date || '';
    const yDow = dowOfDate(yDate);
    const reason = df.yesterday_closed_reason || '店休日';
    closedBanner = `
      <div class="fresh-banner closed-info">
        🛌 店休日ステータス：昨日 <b>${esc(yDate)}${yDow ? '(' + esc(yDow) + ')' : ''}</b> は【店休日】（${esc(reason)}）のため、みんレポのデータ更新はありません（欠損エラーではなく正常状態です／最新営業日 ${esc(hallD)} まで反映済）。
      </div>
    `;
  } else if (closedAfterHall.length > 0) {
    const cListStr = closedAfterHall.map(c => `${c.date}(${dowOfDate(c.date)})`).join('・');
    closedBanner = `
      <div class="fresh-banner closed-info">
        🛌 店休日ステータス：<b>${esc(cListStr)}</b> は登録済みの【店休日】のため、該当日のデータ欠損は正常です。
      </div>
    `;
  }

  const warnBanner = !allSynced && hallD !== '-' && lagging.length > 0 ? `
    <div class="fresh-banner">
      ⚠️ 台番データ未同期あり：みんレポ全体は <b>${esc(hallD)}</b> まで取得済ですが、${lagging.map(m => uMap[m] ? `${esc(SHORT_NAME(m))}(${esc(shortD(uMap[m]))}まで)` : `${esc(SHORT_NAME(m))}(初回データ待ち)`).join('・')} の最新台番が未反映のため、各機種の最新取得データで表示しています。
    </div>
  ` : '';

  const fallbackMachines = MACHINE_ORDER.filter(m => UA.machines[m] && UA.machines[m].is_fallback_model);
  const fallbackBanner = fallbackMachines.length > 0 ? `
    <div class="fresh-banner">
      ℹ️ 汎用小役モデル適用機種：${fallbackMachines.map(m => esc(m)).join('・')}（新台等のためデフォルトモデルで逆算中。<code>data/custom_rules.json</code>に専用スペック追加可能）
    </div>
  ` : '';

  const recentAndUpcomingClosed = CLOSED_DAYS.slice(-6).reverse();
  const closedPillsHtml = recentAndUpcomingClosed.length > 0 ? `
    <div class="closed-pill-row">
      <span>🗓️ 登録済み店休日:</span>
      ${recentAndUpcomingClosed.map(c => `<span class="tag tag-closed" title="${esc(c.reason || '店休日')}">🛌 ${esc(shortD(c.date))}(${esc(dowOfDate(c.date))})</span>`).join('')}
    </div>
  ` : '';

  const hallClosedNote = yesterdayClosed
    ? ` <span style="font-size:0.69rem;color:#a5b4fc;">(${esc(shortD(df.yesterday_closed_date))}は店休)</span>`
    : (todayClosed ? ` <span style="font-size:0.69rem;color:#a5b4fc;">(本日は店休)</span>` : '');

  document.getElementById('freshness-bar').innerHTML = `
    <div class="fresh-head">
      <span>📡 データ取得・鮮度ステータス（どの日までのデータで予想しているか）</span>
      <span style="display:flex;align-items:center;gap:8px;flex-wrap:wrap;">
        <span style="font-size:0.73rem;color:${headStatusColor};">${headStatusText}</span>
        <button type="button" class="btn btn-primary btn-xs" id="btn-quick-update">🔄 データ更新</button>
      </span>
    </div>
    <div class="fresh-grid">
      <div class="fresh-item ${todayClosed || yesterdayClosed ? 'closed' : 'ok'}">
        <div class="fresh-lbl">みんレポ（ホール全体）</div>
        <div class="fresh-val">✅ ${esc(hallD)}${df.hall_latest_dow ? '(' + esc(df.hall_latest_dow) + ')' : ''} まで取得済${hallClosedNote}</div>
      </div>
      <div class="fresh-item ${allSynced ? 'ok' : 'warn'}">
        <div class="fresh-lbl">みんレポ（台番 全${MACHINE_ORDER.length}機種）</div>
        <div class="fresh-val" style="font-size:0.71rem;">${unitSummary || '-'}</div>
      </div>
      <div class="fresh-item">
        <div class="fresh-lbl">参考X（@bugten_maruhan / @nasp_kyk）</div>
        <div class="fresh-val">${esc(df.x_latest_posted_at || '未取得')} <span style="font-size:0.69rem;color:var(--muted);">(店長:${esc((df.x_manager_latest_posted_at || df.x_urajima_latest_posted_at || '-').slice(5, 16))})</span></div>
      </div>
      <div class="fresh-item ok">
        <div class="fresh-lbl">公式LINE</div>
        <div class="fresh-val">${esc(df.line_latest_sent_at || '未登録')} ${df.line_latest_target_date ? `<span style="font-size:0.69rem;color:#6ee7b7;">(対象:${esc(shortD(df.line_latest_target_date))})</span>` : ''}</div>
      </div>
    </div>
    ${closedBanner}
    ${warnBanner}
    ${fallbackBanner}
    ${closedPillsHtml}
  `;
})();

function selectMachine(mName) {
  activeMachine = mName;
  activeExpTab = mName;
  renderVerdictCards();
  renderCalendar7d();
  renderExpSection();
  renderTabs();
  renderActiveMachine();
  renderLearning();
  renderSignalTable();
}

function setCategory(cat) {
  activeCategory = cat;
  const visible = FILTERED_MACHINES();
  if (visible.length && !visible.includes(activeMachine)) {
    activeMachine = visible[0];
    if (activeExpTab !== 'ALL') activeExpTab = visible[0];
  }
  renderVerdictCards();
  renderCalendar7d();
  renderExpSection();
  renderTabs();
  renderActiveMachine();
  renderLearning();
  renderSignalTable();
}

// 1. Today Per-Machine Verdict Cards
function renderVerdictCards() {
  const tj = DE.today_judgement || {};
  const isClosedToday = tj.verdict === 'CLOSED' || tj.is_closed === true;
  const closedHero = isClosedToday ? `
    <div class="closed-day-hero">
      <div style="font-size:1.05rem;font-weight:900;margin-bottom:4px;">🛌 本日 ${esc(tj.date || DATA.target_date)}(${esc(tj.dow || DATA.target_dow)}) は【店休日】です</div>
      <div style="font-size:0.82rem;color:#c7d2fe;">
        ${esc(tj.closed_reason ? `理由: ${tj.closed_reason} ／ ` : '')}${esc(tj.advice || '営業およびみんレポのデータ更新はありません。翌営業日の店休明け傾向をご確認ください。')}
      </div>
    </div>
  ` : '';

  const visibleMachines = FILTERED_MACHINES();
  const cards = visibleMachines.map(mName => {
    const md = BY_M[mName] || {};
    const mt = md.today_judgement || {};
    const mClosed = mt.verdict === 'CLOSED' || mt.is_closed === true;
    const uInfo = UA.machines[mName];
    const cat = MACHINE_CAT(mName);
    const catBadge = cat === 'ハナハナ系'
      ? '<span class="tag tag-hana">🌺 ハナハナ</span>'
      : (cat === 'ジャグラー系' ? '<span class="tag tag-jug">🤡 ジャグラー</span>' : '');
    const kBadge = uInfo && uInfo.koyaku_model_label
      ? `<span class="tag">${esc(uInfo.koyaku_model_label)}</span>`
      : '';
    const top3 = uInfo ? uInfo.top_picks.slice(0, 3).map(u => `<b>${u.unit_no}番</b>`).join(' / ') : '-';
    const best = uInfo && uInfo.top_picks[0] ? `${uInfo.top_picks[0].unit_no}番(${uInfo.top_picks[0].grade}:${uInfo.top_picks[0].score})` : '-';
    const topLabel = uInfo && (uInfo.unit_count || 0) <= 4 ? `全${uInfo.unit_count}台中 本命1台` : `TOP3: ${top3}`;
    const scoreHtml = mClosed
      ? `<div class="vm-score" style="font-size:1.3rem;color:#a5b4fc;">店休</div>`
      : `<div class="vm-score">${mt.score ?? '-'}<span style="font-size:0.75rem;color:var(--muted);">点</span></div>`;
    const pickHtml = mClosed
      ? `<div class="vm-pick" style="color:#c7d2fe;">🛌 本日は店休日のため稼働なし（下は翌営業日向けの参考データ）</div>`
      : `<div class="vm-pick">🎯 本命 ${esc(best)} ／ ${topLabel}</div>`;
    return `
      <div class="vm-card v-${esc(mt.verdict || 'CAUTION')} ${mName === activeMachine ? 'selected' : ''}" data-select-m="${esc(mName)}">
        <div>
          <div class="vm-top">
            <div>
              <div class="vm-name">${esc(mName)}</div>
              <div style="margin-top:3px;">${catBadge}${kBadge}</div>
              <div class="vm-note">${esc(md.note || '')}</div>
            </div>
            ${scoreHtml}
          </div>
          <div class="vm-verdict">${esc(mt.verdict_jp || '-')}</div>
          <ul class="reason-list">
            ${(mt.reasons || []).slice(0, 3).map(r => `<li>${esc(r)}</li>`).join('')}
          </ul>
        </div>
        ${pickHtml}
      </div>
    `;
  }).join('');

  const subbarRight = isClosedToday
    ? `<span>本日ステータス: <b style="color:#a5b4fc;">🛌 店休日（営業なし）</b></span>`
    : `<span>全対象機種総合（参考）: <b>${esc(tj.verdict_jp || '-')} ${tj.score ?? '-'}点</b></span>`;

  document.getElementById('verdict-banner').innerHTML = `
    ${closedHero}
    <div class="verdict-subbar">
      <span>📌 本日 <b>${esc(tj.date || DATA.target_date)}(${esc(tj.dow || DATA.target_dow)})</b> の機種別勝負判定（カードをクリックすると下の分析・台番マップが連動切替します）</span>
      ${subbarRight}
    </div>
    <div class="cat-filter-row">
      <span class="label" style="margin-right:4px;">表示フィルタ:</span>
      <button type="button" class="cat-btn ${activeCategory === 'ALL' ? 'active' : ''}" data-cat="ALL">すべて（${MACHINE_ORDER.length}機種）</button>
      <button type="button" class="cat-btn ${activeCategory === 'ハナハナ系' ? 'active' : ''}" data-cat="ハナハナ系">🌺 ハナハナ系（${hanaCount}機種）</button>
      <button type="button" class="cat-btn ${activeCategory === 'ジャグラー系' ? 'active' : ''}" data-cat="ジャグラー系">🤡 ジャグラー系（${jugCount}機種）</button>
    </div>
    <div class="verdict-3m-grid">${cards || '<div class="insight-box">対象機種の台番データが収集中です。</div>'}</div>
  `;
  document.querySelectorAll('[data-select-m]').forEach(el => {
    el.addEventListener('click', () => selectMachine(el.dataset.selectM));
  });
  document.querySelectorAll('[data-cat]').forEach(el => {
    el.addEventListener('click', () => setCategory(el.dataset.cat));
  });
}

// 2. 7-Day Per-Machine Forecast Calendar
function renderCalendar7d() {
  const fComb = DE.forecast_7d || [];
  const visibleMachines = FILTERED_MACHINES();
  document.getElementById('cal-7d').innerHTML = fComb.map((fc, idx) => {
    if (fc.verdict === 'CLOSED' || fc.is_closed === true) {
      const reason = fc.closed_reason || '店休日';
      return `
        <div class="cal-day closed-day ${idx === 0 ? 'today' : ''}">
          <div class="cal-date">${idx === 0 ? '★ ' : ''}${esc(fc.date.slice(5).replace('-','/'))} (${esc(fc.dow)})</div>
          <div class="cal-closed-box">
            <div>🛌 店休日</div>
            <div class="cal-closed-reason">${esc(reason)}</div>
          </div>
          <div style="font-size:0.68rem;color:#a5b4fc;text-align:center;margin-top:5px;">営業なし</div>
        </div>
      `;
    }
    const rows = visibleMachines.map(mName => {
      const fm = (BY_M[mName] && BY_M[mName].forecast_7d && BY_M[mName].forecast_7d[idx]) || {};
      return `
        <div class="cal-m-row chip-${esc(fm.verdict || 'CAUTION')}">
          <span class="cal-m-lbl">${esc(SHORT_NAME(mName))}</span>
          <span class="cal-m-val">${esc(fm.verdict || '-')} ${fm.score ?? '-'}</span>
        </div>
      `;
    }).join('');
    return `
      <div class="cal-day ${idx === 0 ? 'today' : ''}">
        <div class="cal-date">${idx === 0 ? '★ ' : ''}${esc(fc.date.slice(5).replace('-','/'))} (${esc(fc.dow)})</div>
        ${rows}
        <div style="font-size:0.68rem;color:var(--muted);text-align:center;margin-top:5px;">総合: ${fc.score}点</div>
      </div>
    `;
  }).join('');
}

// 3. Per-machine Best vs Worst Days
function renderExpSection() {
  const visibleMachines = FILTERED_MACHINES();
  const expTabs = [...visibleMachines, 'ALL'];
  if (!expTabs.includes(activeExpTab)) activeExpTab = expTabs[0] || 'ALL';
  document.getElementById('exp-tabs').innerHTML = expTabs.map(t => {
    const lbl = t === 'ALL' ? '全対象機種総合（店舗参考）' : SHORT_NAME(t);
    return `<button type="button" class="tab-btn ${t === activeExpTab ? 'active' : ''}" data-exp-t="${esc(t)}">${esc(lbl)}</button>`;
  }).join('');
  document.querySelectorAll('[data-exp-t]').forEach(btn => {
    btn.addEventListener('click', () => {
      activeExpTab = btn.dataset.expT;
      if (activeExpTab !== 'ALL') {
        activeMachine = activeExpTab;
        renderVerdictCards();
        renderTabs();
        renderActiveMachine();
        renderLearning();
      }
      renderExpSection();
      renderSignalTable();
    });
  });

  let bestList = [], worstList = [], postClosed = null, noteTxt = '';
  if (activeExpTab === 'ALL') {
    bestList = DE.best_conditions || [];
    worstList = DE.worst_conditions || [];
    postClosed = DE.special_stats_era && DE.special_stats_era.post_closed;
    noteTxt = '全対象機種総合（店舗全体参考）';
  } else {
    const md = BY_M[activeExpTab] || {};
    bestList = md.best_conditions || [];
    worstList = md.worst_conditions || [];
    postClosed = md.special_stats && md.special_stats.post_closed;
    noteTxt = `${activeExpTab}（${md.note || ''}）`;
  }

  const fmtRow = (c, cls) => {
    const days = c.days ?? c.days_hall ?? 0;
    const avgD = c.avg_diff !== undefined ? c.avg_diff : c.focus_avg_diff;
    const posR = c.pos_rate !== undefined ? c.pos_rate : c.hall_pos_rate;
    const vTag = c.blended_with_hall ? ' <span style="font-size:0.68rem;color:#c4b5fd;">(店舗補完)</span>' : '';
    return `
      <div class="bw-row">
        <span><b>${esc(c.label)}</b> <span style="color:var(--muted);font-size:0.74rem;">(${days}日)</span>${vTag}</span>
        <span class="${cls}">${c.strength_score}点 ／ 平均${fmtSigned(avgD)}枚 ／ プラス率${posR ?? '-'}%</span>
      </div>
    `;
  };

  const pcBar = postClosed ? `
    <div style="margin-top:10px;padding:9px 12px;border-radius:10px;background:rgba(56,189,248,0.1);border:1px solid rgba(56,189,248,0.3);font-size:0.8rem;display:flex;flex-wrap:wrap;justify-content:space-between;gap:8px;">
      <span>🔥 <b>特記【店休明け】</b>（${esc(noteTxt)}）</span>
      <span class="pos">${postClosed.strength_score}点 ／ 平均${fmtSigned(postClosed.avg_diff !== undefined ? postClosed.avg_diff : postClosed.focus_avg_diff)}枚 ／ プラス率${postClosed.pos_rate !== undefined ? postClosed.pos_rate : postClosed.hall_pos_rate}%</span>
    </div>
  ` : '';

  document.getElementById('bw-grid').innerHTML = `
    <div class="bw-grid">
      <div class="bw-box best">
        <div style="font-weight:800;color:#34d399;margin-bottom:8px;">🔥 勝負した方が良い日 TOP5【${esc(activeExpTab === 'ALL' ? '全対象機種総合' : SHORT_NAME(activeExpTab))}】</div>
        ${bestList.length ? bestList.map(c => fmtRow(c, 'pos')).join('') : '<div style="font-size:0.78rem;color:var(--muted);">データ蓄積中（各条件の実測が溜まり次第表示）</div>'}
      </div>
      <div class="bw-box worst">
        <div style="font-weight:800;color:#fb7185;margin-bottom:8px;">🛑 ダメな日・回避推奨 WORST5【${esc(activeExpTab === 'ALL' ? '全対象機種総合' : SHORT_NAME(activeExpTab))}】</div>
        ${worstList.length ? worstList.map(c => fmtRow(c, 'neg-red')).join('') : '<div style="font-size:0.78rem;color:var(--muted);">データ蓄積中（各条件の実測が溜まり次第表示）</div>'}
      </div>
    </div>
    ${pcBar}
  `;
}

// 4. Unit Tabs & Active Machine Panel
function renderTabs() {
  const visibleMachines = FILTERED_MACHINES();
  document.getElementById('machine-tabs').innerHTML = visibleMachines.map(mName => {
    const info = UA.machines[mName];
    const best = info && info.top_picks && info.top_picks[0] ? `（本命 ${info.top_picks[0].unit_no}番）` : '';
    const icon = MACHINE_CAT(mName) === 'ハナハナ系' ? '🌺 ' : (MACHINE_CAT(mName) === 'ジャグラー系' ? '🤡 ' : '');
    return `<button type="button" class="tab-btn ${mName === activeMachine ? 'active' : ''}" data-m="${esc(mName)}">${icon}${esc(SHORT_NAME(mName))}${best}</button>`;
  }).join('');
  document.querySelectorAll('[data-m]').forEach(btn => {
    btn.addEventListener('click', () => selectMachine(btn.dataset.m));
  });
}

function renderDiffMiniSvg(daysAsc) {
  if (!daysAsc || !daysAsc.length) return '';
  const W = 260, H = 64, PAD_L = 8, PAD_R = 8, PAD_T = 10, PAD_B = 14;
  const plotW = W - PAD_L - PAD_R, plotH = H - PAD_T - PAD_B;
  const vals = daysAsc.map(d => Number(d.diff || 0));
  let minY = Math.min(0, ...vals), maxY = Math.max(0, ...vals);
  const span = Math.max(800, maxY - minY);
  minY -= span * 0.14; maxY += span * 0.14;
  const xOf = i => PAD_L + (daysAsc.length <= 1 ? plotW / 2 : (i / (daysAsc.length - 1)) * plotW);
  const yOf = v => PAD_T + (1 - (v - minY) / (maxY - minY)) * plotH;
  const zY = yOf(0);
  const pts = daysAsc.map((d, i) => `${xOf(i).toFixed(1)},${yOf(Number(d.diff || 0)).toFixed(1)}`).join(' ');
  const dots = daysAsc.map((d, i) => {
    const v = Number(d.diff || 0);
    const col = d.is_high ? '#fbbf24' : (v >= 0 ? '#10b981' : '#f43f5e');
    const lbl = d.date ? d.date.slice(5).replace('-', '/') : '';
    return `<circle cx="${xOf(i).toFixed(1)}" cy="${yOf(v).toFixed(1)}" r="3.2" fill="${col}" />`
      + (i === 0 || i === daysAsc.length - 1 ? `<text x="${xOf(i).toFixed(1)}" y="${H - 2}" fill="#94a3b8" font-size="8.5" text-anchor="${i === 0 ? 'start' : 'end'}">${esc(lbl)}</text>` : '');
  }).join('');
  const lastD = daysAsc[daysAsc.length - 1];
  return `
    <div class="mini-chart-wrap">
      <div class="mini-chart-hdr">
        <span>📈 直近${daysAsc.length}日間 日別差枚推移</span>
        <span>最新: <b class="${Number(lastD.diff) >= 0 ? 'pos' : 'neg-red'}">${fmtSigned(lastD.diff)}枚</b></span>
      </div>
      <svg viewBox="0 0 ${W} ${H}" style="width:100%;height:auto;display:block;">
        <line x1="${PAD_L}" y1="${zY.toFixed(1)}" x2="${W - PAD_R}" y2="${zY.toFixed(1)}" stroke="rgba(148,163,184,0.4)" stroke-dasharray="3 3" />
        <polyline fill="none" stroke="#38bdf8" stroke-width="2" stroke-linejoin="round" points="${pts}" />
        ${dots}
      </svg>
    </div>
  `;
}

function renderActiveMachine() {
  const info = UA.machines[activeMachine];
  const el = document.getElementById('active-machine-panel');
  const hdr = document.getElementById('koyaku-model-header');
  if (!info) {
    if (hdr) hdr.textContent = '機種別小役逆算モデル（8枚ベル／9枚ベル／8枚ブドウ）自動適用';
    el.innerHTML = `<div class="insight-box" style="margin-top:6px;"><b>📡 ${esc(activeMachine || '対象機種')} — 台番データ収集中</b><br>みんレポに台番データが反映され次第、狙い台番号ランキング・台番ヒートマップ・全台データ一覧が自動で生成されます。</div>`;
    return;
  }
  if (hdr) {
    hdr.textContent = `表示中: ${activeMachine}（${info.unit_count}台 ／ 適用小役モデル: ${info.koyaku_model_label || info.koyaku_label}${info.is_fallback_model ? ' [汎用]' : ''}）`;
  }
  const unitMap = {};
  (info.all_units_by_number || []).forEach(u => { unitMap[u.unit_no] = u; });
  const rbGoodTh = RB_GOOD_TH(activeMachine);
  const kGoodTh = K_GOOD_TH(activeMachine);

  const cardsHtml = (info.top_picks || []).map((u, idx) => {
    const st = u.stats;
    const hasHiddenV = (u.tags || []).some(t => t.includes('小役良好') || t.includes('不発') || t.includes('隠れ'));
    const cneg = Number(st.consec_neg_days || 0);
    const negG = Number(st.neg_streak_avg_games || 0);
    let streakBadge = '';
    if (cneg >= 3 && negG >= 1200) {
      streakBadge = `<span class="tag tag-gold">🔥 ${cneg}連凹み(累計${fmtSigned(st.neg_streak_cum_diff)})</span>`;
    } else if (cneg >= 2 && negG < 1200) {
      streakBadge = `<span class="tag" style="background:rgba(244,63,94,0.22);color:#fda4af;border:1px solid rgba(244,63,94,0.4);">⚠ ${cneg}連低稼働放置</span>`;
    } else if (cneg >= 1) {
      streakBadge = `<span class="tag">${cneg}日凹み</span>`;
    }
    const rbHi = st.latest_rb_denom && Number(st.latest_rb_denom) <= rbGoodTh;
    const kHi = st.latest_koyaku && Number(st.latest_koyaku) <= kGoodTh;
    const probGridHtml = `
      <div class="prob-grid">
        <div class="prob-cell">
          <div class="prob-lbl">ボーナス合算</div>
          <div class="prob-val">${esc(st.latest_gassan || '-')}</div>
        </div>
        <div class="prob-cell">
          <div class="prob-lbl">BIG確率 (${st.latest_bb ?? 0}回)</div>
          <div class="prob-val">${esc(st.latest_bb_prob || '-')}</div>
        </div>
        <div class="prob-cell ${rbHi ? 'rb-hi' : ''}">
          <div class="prob-lbl">REG確率 (${st.latest_rb ?? 0}回)${rbHi ? ' ★' : ''}</div>
          <div class="prob-val" style="${rbHi ? 'color:#fbbf24;' : ''}">${esc(st.latest_rb_prob || '-')}</div>
        </div>
        <div class="prob-cell ${kHi ? 'k-hi' : ''}">
          <div class="prob-lbl">${esc(u.koyaku_label)}確率${kHi ? ' 💎' : ''}</div>
          <div class="prob-val" style="${kHi ? 'color:#c4b5fd;' : ''}">${st.latest_koyaku ? '1/' + st.latest_koyaku : '-'}</div>
        </div>
      </div>
    `;
    const sparks = (u.recent_5_days || []).map(d => {
      const cls = d.diff > 0 ? 'pos' : 'neg-red';
      const boxCls = d.is_hidden_v ? 'hidden-v' : (d.is_high ? 'high' : '');
      const rbMini = d.rb_denom ? `R1/${Math.round(d.rb_denom)}` : (d.est_koyaku ? `1/${d.est_koyaku}` : `${d.games}G`);
      return `<div class="spark-cell ${boxCls}">
        <div class="spark-d">${esc(d.date.slice(5).replace('-','/'))}${d.is_hidden_v ? '💎' : (d.is_high ? '★' : '')}</div>
        <div class="spark-v ${cls}">${fmtSigned(d.diff)}</div>
        <div class="spark-d">${esc(rbMini)}</div>
      </div>`;
    }).join('');
    const chartSvg = renderDiffMiniSvg(u.recent_7_days || []);
    return `
      <div class="unit-card ${idx === 0 ? 'top-1' : ''}">
        <div class="unit-head">
          <div class="unit-no-wrap">
            <div class="grade-badge grade-${esc(u.grade)}">#${u.rank}</div>
            <div>
              <div class="unit-no">${u.unit_no}番台</div>
              <div>
                ${streakBadge}
                ${rbHi ? '<span class="tag tag-gold">★REG優秀</span>' : ''}
                ${hasHiddenV ? '<span class="tag tag-violet">💎 隠れ高設定不発</span>' : ''}
                ${u.is_corner ? '<span class="tag tag-gold">角台</span>' : ''}
                <span class="tag">3日累計 ${fmtSigned(st.cum3_diff)}</span>
              </div>
            </div>
          </div>
          <div class="unit-score">
            <div class="label">ランク ${esc(u.grade)}</div>
            <b>${u.score}</b>
          </div>
        </div>
        <ul class="reason-list">${(u.reasons || []).map(r => `<li>${esc(r)}</li>`).join('')}</ul>
        <div style="font-size:0.78rem;color:var(--muted);">
          前日(${esc(st.latest_date || '-')}): <b class="${st.latest_diff > 0 ? 'pos' : 'neg-red'}">${fmtSigned(st.latest_diff)}枚</b> ／ ${Number(st.latest_games || 0).toLocaleString()}G
        </div>
        ${probGridHtml}
        ${chartSvg}
        <div class="spark-row">${sparks}</div>
      </div>
    `;
  }).join('');

  const rows = info.island_rows || [(info.all_units_by_number || []).map(u => u.unit_no)];
  const rowNames = info.island_row_names || [];
  const islandHtml = rows.map((rowUnits, rIdx) => {
    const cells = rowUnits.map(uno => {
      const u = unitMap[uno];
      if (!u) return '';
      const st = u.stats;
      const kStr = st.latest_koyaku ? `1/${st.latest_koyaku}` : '-';
      const warnIcon = (u.warnings && u.warnings.length) ? ' ⚠' : '';
      const hvIcon = (u.tags || []).some(t => t.includes('小役良好') || t.includes('不発')) ? '💎' : '';
      const cneg = Number(st.consec_neg_days || 0);
      const negG = Number(st.neg_streak_avg_games || 0);
      const streakMini = (cneg >= 3 && negG >= 1200) ? ` <span style="color:#fbbf24;font-weight:800;">🔥${cneg}凹</span>` : '';
      const cornerBadge = u.is_corner ? ' [角]' : '';
      return `
        <div class="island-cell grade-${esc(u.grade)}-box">
          <div class="island-no">${hvIcon}${u.unit_no}番${warnIcon}</div>
          <div class="island-sc"><b>${esc(u.grade)}</b> ${u.score} (#${u.rank})${cornerBadge}</div>
          <div class="island-diff ${st.latest_diff > 0 ? 'pos' : 'neg-red'}">前:${fmtSigned(st.latest_diff)}${streakMini}</div>
          <div class="spark-d">${esc(info.koyaku_label)}:${esc(kStr)}</div>
        </div>
      `;
    }).join('');
    return `<div class="island-row-wrap"><div class="island-row-title">${esc(rowNames[rIdx] || `ブロック${rIdx + 1}`)}</div><div class="island-row">${cells}</div></div>`;
  }).join('');

  const cautions = (info.caution_units || []).slice(0, 5);
  const cautionHtml = cautions.length ? `
    <div class="caution-box">
      <b>⚠️ 警戒・ハズレ注意台：</b>
      ${cautions.map(c => `<span style="margin-right:10px;"><b>${c.unit_no}番</b>（${esc(c.warnings[0])}）</span>`).join('')}
    </div>
  ` : '';

  const df = UA.data_freshness || {};
  const hallD = df.hall_latest_date || '';
  const unitD = info.latest_unit_date || '';
  const isLagging = hallD && unitD && unitD < hallD;
  const basisBanner = isLagging
    ? `<div class="fresh-banner" style="margin:0 0 12px 0;">⚠️ この機種の台番データは <b>${esc(unitD)} 終了時点</b> です（${esc(hallD)} の台番未取得のため前日までのデータで暫定表示中）。</div>`
    : `<div style="font-size:0.78rem;color:#6ee7b7;margin-bottom:10px;">✅ 基準台番データ：<b>${esc(unitD || '-')} 終了時点</b>（全${info.unit_count}台 ／ 小役モデル: ${esc(info.koyaku_model_label || info.koyaku_label)} ／ REG優良基準: 1/${rbGoodTh}以下 ／ 小役優良基準: 1/${kGoodTh}以下）</div>`;

  const allUnitsTableHtml = buildPrevAllUnitsSection(info);
  const matrixSectionHtml = buildDailyMatrixSection(info);

  el.innerHTML = `${basisBanner}<div class="unit-grid">${cardsHtml}</div>${cautionHtml}<div style="margin-top:18px;"><div class="label">🗺️ 台番ヒートマップ（🔥N凹＝3日以上連続凹み上げ候補 ／ 💎＝小役良好不発 ／ ⚠＝警戒台 ／ 金=S 緑=A 青=B）</div>${islandHtml}</div>${allUnitsTableHtml}${matrixSectionHtml}`;
  bindAllUnitsAndMatrixEvents(info);
}

let allUnitsSort = { key: 'unit_no', dir: 1 };

function buildPrevAllUnitsSection(info) {
  const units = (info.all_units_by_number || []).slice();
  if (!units.length) return '';
  const rbGoodTh = RB_GOOD_TH(activeMachine);
  const kGoodTh = K_GOOD_TH(activeMachine);
  const kLbl = info.koyaku_label || '小役';
  const latestD = info.latest_unit_date || '-';

  const valOf = (u, k) => {
    const st = u.stats || {};
    switch (k) {
      case 'unit_no': return Number(u.unit_no || 0);
      case 'games': return Number(st.latest_games ?? -1);
      case 'diff': return Number(st.latest_diff ?? -999999);
      case 'payout': return Number(st.latest_payout_rate ?? -1);
      case 'gassan': return Number(st.latest_gassan_denom ?? 999999);
      case 'bb': return Number(st.latest_bb_denom ?? 999999);
      case 'rb': return Number(st.latest_rb_denom ?? 999999);
      case 'koyaku': return Number(st.latest_koyaku ?? 999999);
      case 'rank': return Number(u.rank ?? 999);
      case 'score': return Number(u.score ?? -1);
      default: return Number(u.unit_no || 0);
    }
  };
  units.sort((a, b) => {
    const av = valOf(a, allUnitsSort.key);
    const bv = valOf(b, allUnitsSort.key);
    if (av !== bv) return (av - bv) * allUnitsSort.dir;
    return Number(a.unit_no) - Number(b.unit_no);
  });

  const arrow = k => allUnitsSort.key === k ? (allUnitsSort.dir === 1 ? ' ▲' : ' ▼') : '';
  const trs = units.map(u => {
    const st = u.stats || {};
    const rbHi = st.latest_rb_denom && Number(st.latest_rb_denom) <= rbGoodTh;
    const kHi = st.latest_koyaku && Number(st.latest_koyaku) <= kGoodTh;
    const tags = [];
    if (st.latest_is_high) tags.push('<span class="mini-tag mt-hi">高設定</span>');
    if (st.latest_is_hidden_v) tags.push('<span class="mini-tag mt-hv">隠れV</span>');
    if (st.latest_is_trap) tags.push('<span class="mini-tag mt-tr">誤爆罠</span>');
    const rkTag = u.rank <= (info.top_pick_count || 5)
      ? `<span class="mini-tag mt-rk">#${u.rank} (${esc(u.grade)}:${u.score})</span>`
      : `#${u.rank} (${esc(u.grade)}:${u.score})`;
    const diffCls = Number(st.latest_diff || 0) > 0 ? 'pos' : (Number(st.latest_diff || 0) < 0 ? 'neg-red' : '');
    return `
      <tr>
        <td class="col-sticky"><b>${u.unit_no}番</b>${u.is_corner ? ' <span style="color:var(--gold);font-size:0.68rem;">角</span>' : ''}</td>
        <td>${Number(st.latest_games || 0).toLocaleString()}G</td>
        <td class="${diffCls}"><b>${fmtSigned(st.latest_diff)}枚</b></td>
        <td>${st.latest_payout_rate !== null && st.latest_payout_rate !== undefined ? st.latest_payout_rate + '%' : '-'}</td>
        <td><b>${esc(st.latest_gassan || '-')}</b></td>
        <td>${esc(st.latest_bb_prob || '-')} <span style="color:var(--muted);">(${st.latest_bb ?? 0})</span></td>
        <td style="${rbHi ? 'color:#fbbf24;font-weight:800;' : ''}">${esc(st.latest_rb_prob || '-')} <span style="color:var(--muted);">(${st.latest_rb ?? 0})</span></td>
        <td style="${kHi ? 'color:#c4b5fd;font-weight:800;' : ''}">${st.latest_koyaku ? '1/' + st.latest_koyaku : '-'}</td>
        <td style="text-align:left;">${tags.join('') || '<span style="color:var(--muted);">-</span>'}</td>
        <td>${rkTag}</td>
        <td class="${Number(st.cum3_diff || 0) > 0 ? 'pos' : 'neg-red'}">${fmtSigned(st.cum3_diff)}枚${st.consec_neg_days >= 3 ? ` (🔥${st.consec_neg_days}凹)` : ''}</td>
      </tr>
    `;
  }).join('');

  const histMachineUrl = `/history.html?machine=${encodeURIComponent(activeMachine)}`;
  return `
    <div class="data-sub-section">
      <div class="data-sub-head">
        <div>
          <div class="label" style="margin:0;">📋 前日（${esc(latestD)}）全台詳細データ一覧（台番号順／見出しクリックで並び替え）</div>
          <div style="font-size:0.72rem;color:var(--muted);">予想外の台も含む全${units.length}台の総回転数・差枚・出率・合算・BB・RB・${esc(kLbl)}確率</div>
        </div>
        <div class="sub-tab-row">
          <a class="sub-tab-btn" href="${histMachineUrl}" style="text-decoration:none;color:#fde68a;border-color:rgba(245,158,11,0.45);">📜 過去1年分を見る↗</a>
          <button type="button" class="sub-tab-btn" id="btn-sort-unit-no">台番順に戻す</button>
          <button type="button" class="sub-tab-btn" id="btn-csv-prev-all">⬇ 前日全台CSV</button>
        </div>
      </div>
      <div class="wide-table-wrap">
        <table class="wide-table">
          <thead>
            <tr>
              <th class="col-sticky sortable" data-usort="unit_no">台番${arrow('unit_no')}</th>
              <th class="sortable" data-usort="games">総回転数${arrow('games')}</th>
              <th class="sortable" data-usort="diff">差枚数${arrow('diff')}</th>
              <th class="sortable" data-usort="payout">出率${arrow('payout')}</th>
              <th class="sortable" data-usort="gassan">合算${arrow('gassan')}</th>
              <th class="sortable" data-usort="bb">BB確率(回)${arrow('bb')}</th>
              <th class="sortable" data-usort="rb">RB確率(回)${arrow('rb')}</th>
              <th class="sortable" data-usort="koyaku">${esc(kLbl)}確率${arrow('koyaku')}</th>
              <th style="text-align:left;">前日挙動</th>
              <th class="sortable" data-usort="rank">本日予想順位${arrow('rank')}</th>
              <th>直近3日累計</th>
            </tr>
          </thead>
          <tbody>${trs}</tbody>
        </table>
      </div>
    </div>
  `;
}

let activeMatrixData = null;

function renderDailyMatrixTableHtml(mx, periodLabel, sumHeaderLabel) {
  if (!mx || !mx.dates || !mx.dates.length) {
    return '<div class="insight-box" style="margin:8px 0 0;">選択した期間のデータはありません（途中導入機種の場合は導入日以降の月を選択してください）。</div>';
  }
  const dateThs = mx.dates.map((d, i) => `<th>${esc(d.slice(5).replace('-', '/'))}<br><span style="font-weight:500;color:var(--muted);">(${esc((mx.dows || [])[i] || '')})</span></th>`).join('');
  const avgTds = (mx.day_avg || []).map(v => {
    if (v === null || v === undefined) return '<td>-</td>';
    const cls = v > 0 ? 'pos' : (v < 0 ? 'neg-red' : '');
    return `<td class="${cls}"><b>${fmtSigned(v)}</b></td>`;
  }).join('');
  const posTds = (mx.day_pos || []).map(s => `<td style="color:var(--muted);">${esc(s)}</td>`).join('');

  const bodyRows = (mx.rows || []).map(row => {
    const cells = (row.diffs || []).map(v => {
      if (v === null || v === undefined) return '<td style="color:var(--muted);">-</td>';
      const num = Number(v);
      let cls = '';
      if (num >= 1500) cls = 'mx-hi';
      else if (num > 0) cls = 'mx-pos';
      else if (num <= -1500) cls = 'mx-big-neg';
      else if (num < 0) cls = 'mx-neg';
      return `<td class="${cls}">${fmtSigned(num)}</td>`;
    }).join('');
    return `
      <tr>
        <td class="col-sticky"><b>${row.unit_no}番</b></td>
        <td class="${row.sum_all > 0 ? 'pos' : 'neg-red'}">${fmtSigned(row.sum_all)}</td>
        <td class="${row.avg_all > 0 ? 'pos' : 'neg-red'}">${fmtSigned(row.avg_all)}</td>
        <td>${row.pos_rate}%</td>
        ${cells}
      </tr>
    `;
  }).join('');

  return `
    <div style="font-size:0.72rem;color:var(--muted);margin-bottom:6px;">
      表示中：<b>${esc(periodLabel)}</b>（${mx.dates.length}営業日：${esc(mx.dates[mx.dates.length - 1])} 〜 ${esc(mx.dates[0])} ／ 左ほど最新日・横スクロール対応）
    </div>
    <div class="wide-table-wrap">
      <table class="wide-table">
        <thead>
          <tr>
            <th class="col-sticky">台番</th>
            <th>${esc(sumHeaderLabel)}</th>
            <th>平均</th>
            <th>勝率</th>
            ${dateThs}
          </tr>
        </thead>
        <tbody>
          <tr style="background:rgba(30,41,59,0.85);">
            <td class="col-sticky"><b>機種平均</b></td>
            <td>-</td><td>-</td><td>-</td>
            ${avgTds}
          </tr>
          <tr style="background:rgba(30,41,59,0.65);">
            <td class="col-sticky" style="color:var(--muted);">プラス台数</td>
            <td>-</td><td>-</td><td>-</td>
            ${posTds}
          </tr>
          ${bodyRows}
        </tbody>
      </table>
    </div>
  `;
}

function buildDailyMatrixSection(info) {
  const mx = info.daily_matrix;
  if (!mx || !mx.dates || !mx.dates.length) return '';
  activeMatrixData = mx;

  const totalEraDays = AVAILABLE_MONTHS.reduce((acc, m) => acc + Number(m.days || 0), 0);
  const monthOpts = [
    `<option value="recent35" ${matrixPeriod === 'recent35' ? 'selected' : ''}>直近${mx.dates.length}営業日（初期表示）</option>`,
    ...AVAILABLE_MONTHS.map(m =>
      `<option value="${esc(m.month)}" ${matrixPeriod === m.month ? 'selected' : ''}>${esc(fmtMonthLabel(m.month))}${m.days ? `（${m.days}日）` : ''}</option>`
    ),
    `<option value="all" ${matrixPeriod === 'all' ? 'selected' : ''}>全期間まとめ（${esc(ERA_SHORT)}〜${totalEraDays ? '最大' + totalEraDays + '日' : '1年分'}）</option>`
  ].join('');

  return `
    <div class="data-sub-section" id="daily-matrix-section">
      <div class="data-sub-head">
        <div>
          <div class="label" style="margin:0;">📊 日ごと × 台番号ごと 差枚マトリクス（月別／1年分切替対応）</div>
          <div style="font-size:0.72rem;color:var(--muted);">金＝+1,500枚以上 ／ 緑＝プラス ／ 薄赤＝マイナス ／ 濃赤＝-1,500枚以下</div>
        </div>
        <div class="sub-tab-row">
          <select class="period-sel" id="matrix-period-sel" aria-label="差枚マトリクスの表示期間">${monthOpts}</select>
          <button type="button" class="sub-tab-btn" id="btn-csv-matrix">⬇ マトリクスCSV</button>
        </div>
      </div>
      <div id="daily-matrix-body">
        ${renderDailyMatrixTableHtml(mx, `直近${mx.dates.length}営業日`, `${ERA_SHORT}〜累計`)}
      </div>
    </div>
  `;
}

function mergeMatrices(matrixList) {
  const dates = [];
  const dows = [];
  const day_avg = [];
  const day_pos = [];
  const unitSet = new Set();
  const cellMap = {};

  matrixList.forEach(mx => {
    if (!mx || !Array.isArray(mx.dates)) return;
    mx.dates.forEach((d, idx) => {
      if (dates.includes(d)) return;
      dates.push(d);
      dows.push((mx.dows || [])[idx] || dowOfDate(d));
      day_avg.push((mx.day_avg || [])[idx] ?? null);
      day_pos.push((mx.day_pos || [])[idx] || '-');
    });
    (mx.rows || []).forEach(r => {
      unitSet.add(Number(r.unit_no));
      (mx.dates || []).forEach((d, idx) => {
        const v = (r.diffs || [])[idx];
        if (v !== null && v !== undefined) {
          cellMap[`${r.unit_no}|${d}`] = Number(v);
        }
      });
    });
  });

  const orderIdx = dates.map((d, i) => ({ d, i })).sort((a, b) => b.d.localeCompare(a.d));
  const sortedDates = orderIdx.map(x => dates[x.i]);
  const sortedDows = orderIdx.map(x => dows[x.i]);
  const sortedAvg = orderIdx.map(x => day_avg[x.i]);
  const sortedPos = orderIdx.map(x => day_pos[x.i]);

  const sortedUnits = Array.from(unitSet).sort((a, b) => a - b);
  const rows = sortedUnits.map(u => {
    const diffs = sortedDates.map(d => {
      const k = `${u}|${d}`;
      return Object.prototype.hasOwnProperty.call(cellMap, k) ? cellMap[k] : null;
    });
    const present = diffs.filter(v => v !== null);
    const sum_all = present.reduce((a, b) => a + b, 0);
    const avg_all = present.length ? Math.round(sum_all / present.length) : 0;
    const pos_rate = present.length ? Math.round((present.filter(v => v > 0).length / present.length) * 1000) / 10 : 0;
    return { unit_no: u, sum_all, avg_all, pos_rate, diffs };
  });
  return { dates: sortedDates, dows: sortedDows, day_avg: sortedAvg, day_pos: sortedPos, rows };
}

async function applyMatrixPeriod(info, period) {
  const bodyEl = document.getElementById('daily-matrix-body');
  if (!bodyEl || !info) return;
  const targetMachine = activeMachine;
  if (period === 'recent35') {
    activeMatrixData = info.daily_matrix;
    bodyEl.innerHTML = renderDailyMatrixTableHtml(info.daily_matrix, `直近${(info.daily_matrix?.dates || []).length}営業日`, `${ERA_SHORT}〜累計`);
    return;
  }
  bodyEl.innerHTML = `<div class="cloud-status st-loading" style="margin-top:6px;">⏳ ${period === 'all' ? '全期間（全月分）' : esc(fmtMonthLabel(period))}の差枚マトリクスを読み込み中…</div>`;
  try {
    if (period === 'all') {
      const shards = await Promise.all(AVAILABLE_MONTHS.map(m => loadMonthShard(m.month).catch(() => null)));
      if (activeMachine !== targetMachine || matrixPeriod !== period) return;
      const list = shards.map(s => s && s.machines && s.machines[targetMachine] && s.machines[targetMachine].matrix).filter(Boolean);
      const merged = mergeMatrices(list);
      activeMatrixData = merged;
      bodyEl.innerHTML = renderDailyMatrixTableHtml(merged, `全期間（${ERA_SHORT}〜）`, '全期間累計');
      showToast(`✅ ${SHORT_NAME(targetMachine)} 全期間（${merged.dates.length}営業日）を表示しました`, 'ok', 2800);
    } else {
      const shard = await loadMonthShard(period);
      if (activeMachine !== targetMachine || matrixPeriod !== period) return;
      const mObj = shard && shard.machines && shard.machines[targetMachine];
      const mx = mObj ? mObj.matrix : null;
      activeMatrixData = mx;
      bodyEl.innerHTML = renderDailyMatrixTableHtml(mx, fmtMonthLabel(period), `${period.slice(5)}月累計`);
    }
  } catch (err) {
    if (activeMachine !== targetMachine) return;
    if (err && err.message === 'AUTH_EXPIRED') {
      bodyEl.innerHTML = `<div class="cloud-status st-err">🔒 ログインの有効期限が切れました。<button type="button" class="btn btn-primary btn-xs" style="margin-left:8px;" onclick="location.reload()">再読み込みしてログイン</button></div>`;
      showToast('🔒 ログイン有効期限切れ：再読み込みしてください', 'err');
    } else {
      bodyEl.innerHTML = `<div class="cloud-status st-err">⚠ 月別データの読み込みに失敗しました（${esc(err?.message || '通信エラー')}）。<button type="button" class="btn btn-xs" style="margin-left:8px;" id="btn-retry-matrix">再試行</button></div>`;
      const retryBtn = document.getElementById('btn-retry-matrix');
      if (retryBtn) retryBtn.addEventListener('click', () => applyMatrixPeriod(info, period));
    }
  }
}

function downloadCsvText(filename, rows) {
  const csv = String.fromCharCode(0xFEFF) + rows.map(r => r.map(v => `"${String(v ?? '').replace(/"/g, '""')}"`).join(',')).join(String.fromCharCode(10));
  const blob = new Blob([csv], { type: 'text/csv;charset=utf-8;' });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = filename;
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1500);
  showToast(`⬇ CSVをダウンロードしました（${filename}）`, 'ok', 3000);
}

function bindAllUnitsAndMatrixEvents(info) {
  document.querySelectorAll('[data-usort]').forEach(th => {
    th.addEventListener('click', () => {
      const k = th.dataset.usort;
      if (allUnitsSort.key === k) {
        allUnitsSort.dir *= -1;
      } else {
        allUnitsSort.key = k;
        allUnitsSort.dir = (k === 'unit_no' || k === 'rank' || k === 'gassan' || k === 'bb' || k === 'rb' || k === 'koyaku') ? 1 : -1;
      }
      renderActiveMachine();
    });
  });
  const resetBtn = document.getElementById('btn-sort-unit-no');
  if (resetBtn) {
    resetBtn.addEventListener('click', () => {
      allUnitsSort = { key: 'unit_no', dir: 1 };
      renderActiveMachine();
    });
  }
  const mxSel = document.getElementById('matrix-period-sel');
  if (mxSel) {
    mxSel.addEventListener('change', () => {
      matrixPeriod = mxSel.value;
      applyMatrixPeriod(info, matrixPeriod);
    });
    if (matrixPeriod !== 'recent35') {
      applyMatrixPeriod(info, matrixPeriod);
    }
  }
  const csvPrevBtn = document.getElementById('btn-csv-prev-all');
  if (csvPrevBtn) {
    csvPrevBtn.addEventListener('click', () => {
      const units = (info.all_units_by_number || []).slice().sort((a, b) => a.unit_no - b.unit_no);
      const kLbl = info.koyaku_label || '小役';
      const rows = [['機種名', '日付', '台番', '総回転数', '差枚数', '出率(%)', '合算', 'BB回数', 'BB確率', 'RB回数', 'RB確率', kLbl + '確率', '高設定', '隠れV', '誤爆罠', '本日予想順位', '本日スコア']];
      units.forEach(u => {
        const st = u.stats || {};
        rows.push([
          activeMachine, st.latest_date || '', u.unit_no, st.latest_games ?? '', st.latest_diff ?? '',
          st.latest_payout_rate ?? '', st.latest_gassan || '', st.latest_bb ?? '', st.latest_bb_prob || '',
          st.latest_rb ?? '', st.latest_rb_prob || '', st.latest_koyaku ? '1/' + st.latest_koyaku : '',
          st.latest_is_high ? '1' : '0', st.latest_is_hidden_v ? '1' : '0', st.latest_is_trap ? '1' : '0',
          u.rank, u.score
        ]);
      });
      downloadCsvText(`maruhan_keyaki_prev_all_${SHORT_NAME(activeMachine)}_${info.latest_unit_date || 'latest'}.csv`, rows);
    });
  }
  const csvMxBtn = document.getElementById('btn-csv-matrix');
  if (csvMxBtn) {
    csvMxBtn.addEventListener('click', () => {
      const mx = activeMatrixData || info.daily_matrix;
      if (!mx || !mx.dates || !mx.dates.length) {
        showToast('⚠ 出力できるマトリクスデータがありません', 'warn');
        return;
      }
      const pTag = matrixPeriod === 'recent35' ? 'recent35' : matrixPeriod;
      const rows = [['台番', '期間累計', '期間平均', '勝率(%)', ...mx.dates]];
      (mx.rows || []).forEach(r => {
        rows.push([r.unit_no, r.sum_all, r.avg_all, r.pos_rate, ...(r.diffs || []).map(v => v ?? '')]);
      });
      downloadCsvText(`maruhan_keyaki_matrix_${SHORT_NAME(activeMachine)}_${pTag}.csv`, rows);
    });
  }
}

// 5. Learning & Daily Rule Inference Panel
function renderLearning() {
  const info = UA.machines[activeMachine];
  const el = document.getElementById('learning-panel');
  if (!info || !info.learning) {
    el.innerHTML = `<div class="insight-box"><b>【${esc(activeMachine || '対象機種')} 学習レポート】</b><br>みんレポの台番データが蓄積され次第（3営業日分〜）自動でウォークフォワード学習・法則推理を開始します。</div>`;
    return;
  }
  const l = info.learning;
  const ra = info.rule_audit || null;

  let auditHtml = '';
  if (ra) {
    const db = ra.dip_bias_check || {};
    const warnDip = String(db.status || '').includes('注意') || Number(db.dip_ratio_pct || 0) > 60;
    const dipMeterHtml = `
      <div class="dip-meter ${warnDip ? 'warn' : ''}">
        <b>⚖️ 凹み台偏重セルフチェック：</b> ${esc(db.status || '-')}<br>
        <span style="color:var(--muted);font-size:0.75rem;">
          凹み重み <b>${db.dip_weight_pct ?? '-'}%</b>（上限22%） ／ REG＋小役系重み <b>${db.rb_koyaku_weight_pct ?? '-'}%</b> ／ 本日予想TOP${db.top_picks_total || 0}内の連凹み台：<b>${db.top_picks_dip_count ?? 0}/${db.top_picks_total || 0}台（${db.dip_ratio_pct ?? 0}%）</b>
        </span>
      </div>
    `;
    const checkItemsHtml = (ra.daily_checklist || []).map(c => {
      const pCls = c.priority === '最優先' ? 'p-hot' : (c.priority === '警戒' ? 'p-warn' : (c.priority === '必須' ? 'p-req' : ''));
      return `
        <div class="check-item ${pCls}">
          <div class="check-title">[${esc(c.priority)}] ${esc(c.title)}</div>
          <div class="check-detail">${esc(c.detail)}</div>
        </div>
      `;
    }).join('');
    const hypRows = (ra.hypotheses || []).map(h => `
      <tr>
        <td><b>${esc(h.label)}</b></td>
        <td style="white-space:nowrap;">${esc(h.status)}</td>
        <td class="${(h.r14_edge ?? 0) >= 80 ? 'pos' : ((h.r14_edge ?? 0) < 0 ? 'neg-red' : '')}">${h.r14_edge !== null && h.r14_edge !== undefined ? fmtSigned(h.r14_edge) + '枚' : '-'} <span style="color:var(--muted);font-size:0.7rem;">(${h.r14_n}件)</span></td>
        <td class="${(h.all_edge ?? 0) >= 60 ? 'pos' : ((h.all_edge ?? 0) < 0 ? 'neg-red' : '')}">${h.all_edge !== null && h.all_edge !== undefined ? fmtSigned(h.all_edge) + '枚' : '-'} <span style="color:var(--muted);font-size:0.7rem;">(${h.all_n}件)</span></td>
        <td>${h.r14_high_rate ?? h.all_high_rate ?? '-'}%</td>
      </tr>
    `).join('');
    auditHtml = `
      ${dipMeterHtml}
      <div class="label" style="margin-bottom:6px;">🔎 本日の高設定法則推理 ＆ 自動チェック項目（直近14日トレンド連動）</div>
      <div class="checklist-box">${checkItemsHtml}</div>
      <div class="label" style="margin:10px 0 6px;">🧪 12法則の効き目比較（全期間${esc(ERA_SHORT)}〜 vs 直近14日トレンド）</div>
      <div class="table-wrap" style="max-height:240px;margin-bottom:14px;">
        <table>
          <thead><tr><th>仮説・チェック法則</th><th>今の状態</th><th>直近14日エッジ</th><th>全期間エッジ</th><th>高設定率</th></tr></thead>
          <tbody>${hypRows}</tbody>
        </table>
      </div>
    `;
  }

  const wBars = (l.weights || []).map((w, i) => `
    <div class="bar-row">
      <div>${esc(w.label)}</div>
      <div class="bar-track"><div class="bar-inner ${i < 2 ? 'hot' : ''}" style="width:${Math.min(100, w.pct * 3.5)}%"></div></div>
      <div style="text-align:right;font-weight:700;">${w.pct}%</div>
    </div>
  `).join('');
  const streakRows = (l.streak_stats || []).map(s => {
    const edgeCls = (s.edge_medals ?? 0) >= 80 ? 'pos' : ((s.edge_medals ?? 0) < 0 ? 'neg-red' : '');
    const avgCls = (s.avg_diff ?? 0) > 0 ? 'pos' : 'neg-red';
    return `
      <tr>
        <td><b>${esc(s.label)}</b></td>
        <td>${s.samples}件</td>
        <td class="${avgCls}">${s.avg_diff !== null && s.avg_diff !== undefined ? fmtSigned(s.avg_diff) + '枚' : '-'}</td>
        <td class="${edgeCls}">${s.edge_medals !== null && s.edge_medals !== undefined ? fmtSigned(s.edge_medals) + '枚' : '-'}</td>
        <td>${s.win_rate ?? '-'}%</td>
        <td>${s.high_rate ?? '-'}%</td>
      </tr>
    `;
  }).join('');
  const streakTableHtml = streakRows ? `
    <div class="label" style="margin:14px 0 6px;">📉 連日凹み上げ傾向（${esc(ERA_SHORT)}〜実測：3日以上連続凹みで上げ期待UP・1〜2日凹み/低稼働は回避）</div>
    <div class="table-wrap" style="max-height:230px;">
      <table>
        <thead><tr><th>状態</th><th>サンプル</th><th>翌日平均</th><th>機種比エッジ</th><th>勝率</th><th>高設定率</th></tr></thead>
        <tbody>${streakRows}</tbody>
      </table>
    </div>
  ` : '';

  const allMachineEvals = (UA.all_evaluations || []).filter(e => e.machine_name === activeMachine);
  const evalSource = allMachineEvals.length ? allMachineEvals : (l.recent_evaluations || []);
  const evalMonths = Array.from(new Set(evalSource.map(e => String(e.date || '').slice(0, 7)).filter(Boolean))).sort().reverse();
  const filteredEvals = evalPeriod === 'recent20'
    ? evalSource.slice(0, 20)
    : (evalPeriod === 'all' ? evalSource : evalSource.filter(e => String(e.date || '').startsWith(evalPeriod + '-')));

  const evalSelOpts = [
    `<option value="recent20" ${evalPeriod === 'recent20' ? 'selected' : ''}>直近20日</option>`,
    `<option value="all" ${evalPeriod === 'all' ? 'selected' : ''}>全期間（${evalSource.length}日）</option>`,
    ...evalMonths.map(ym => `<option value="${esc(ym)}" ${evalPeriod === ym ? 'selected' : ''}>${esc(fmtMonthLabel(ym))}</option>`)
  ].join('');

  const evalK = l.eval_top_k || ((info.unit_count || 0) <= 4 ? 1 : 3);
  const evalKLabel = evalK === 1 ? '本命(TOP1)' : `TOP${evalK}`;
  const evalRows = filteredEvals.map(ev => {
    const evDenom = ev.eval_top_k || (ev.top3_units || []).length || evalK;
    const histUrl = `/history.html?date=${encodeURIComponent(ev.date)}&machine=${encodeURIComponent(activeMachine)}`;
    return `
    <tr>
      <td style="white-space:nowrap;"><a class="inline-link" href="${histUrl}">${esc(ev.date.slice(2).replace(/-/g,'/'))}(${esc(ev.dow)})</a></td>
      <td>${(ev.top3_units || []).map(n => n + '番').join(', ')}</td>
      <td class="${ev.top3_avg_diff > 0 ? 'pos' : 'neg-red'}">${fmtSigned(ev.top3_avg_diff)}</td>
      <td class="${ev.machine_avg_diff > 0 ? 'pos' : 'neg'}">${fmtSigned(ev.machine_avg_diff)}</td>
      <td class="${ev.edge_medals >= 0 ? 'pos' : 'neg-red'}">${fmtSigned(ev.edge_medals)}</td>
      <td>${ev.top3_win_count}/${evDenom} (高${ev.top3_high_count})</td>
    </tr>
  `;
  }).join('');

  el.innerHTML = `<div class="insight-box"><b>【${esc(activeMachine)} ${esc(ERA_SHORT)}〜学習レポート】</b><br>${esc(l.learned_insight)}</div>${auditHtml}<div class="label" style="margin-bottom:8px;">現在の学習済み重み（REG重視・凹み上限22%・バイアス抑制）</div>${wBars}${streakTableHtml}<div style="display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:6px;margin:14px 0 8px;"><div class="label" style="margin:0;">日別 答え合わせ検証ログ（日付タップで詳細へ）</div><select class="period-sel" id="eval-period-sel" aria-label="検証ログの期間">${evalSelOpts}</select></div><div class="table-wrap" style="max-height:280px;"><table><thead><tr><th>日付</th><th>予想${evalKLabel}台番</th><th>${evalKLabel}平均</th><th>機種平均</th><th>エッジ</th><th>勝/高設定</th></tr></thead><tbody>${evalRows || '<tr><td colspan="6" style="color:var(--muted);">該当期間の検証データはありません</td></tr>'}</tbody></table></div>`;

  const evalSel = document.getElementById('eval-period-sel');
  if (evalSel) {
    evalSel.addEventListener('change', () => {
      evalPeriod = evalSel.value;
      renderLearning();
    });
  }
}

// 6. Per-machine X & LINE Signal Correlation Table + Feed Tabs
function renderSignalTable() {
  const isAll = activeExpTab === 'ALL';
  const list = isAll ? (DE.x_signal_stats_era || []) : ((BY_M[activeExpTab] && BY_M[activeExpTab].signal_stats) || []);
  document.getElementById('sig-machine-label').textContent = isAll ? '表示中: 全対象機種総合' : `表示中: ${SHORT_NAME(activeExpTab)}`;

  const rows = list.filter(s => (s.days ?? s.days_hall ?? 0) > 0).map(s => {
    const days = s.days ?? s.days_hall ?? 0;
    const avgD = s.avg_diff !== undefined ? s.avg_diff : s.focus_avg_diff;
    const posR = s.pos_rate !== undefined ? s.pos_rate : s.hall_pos_rate;
    const badge = s.source === 'LINE' ? '<span class="tag" style="background:rgba(16,185,129,0.2);color:#6ee7b7;">LINE</span>' : '<span class="tag" style="background:rgba(245,158,11,0.2);color:#fde68a;">X</span>';
    return `
      <tr>
        <td>${badge} ${esc(s.label)}</td>
        <td>${days}日</td>
        <td class="${s.strength_score >= 58 ? 'pos' : (s.strength_score < 42 ? 'neg-red' : '')}">${s.strength_score}点</td>
        <td class="${(avgD ?? 0) >= 0 ? 'pos' : 'neg-red'}">${avgD !== null && avgD !== undefined ? fmtSigned(avgD) + '枚' : '-'}</td>
        <td>${posR ?? '-'}%</td>
      </tr>
    `;
  }).join('');

  document.getElementById('x-sig-panel').innerHTML = `
    <div class="label" style="margin-bottom:6px;">📊 示唆タイプ別の翌日/当日実績（${esc(ERA_SHORT)}〜実測・機種タブ連動）</div>
    <div class="table-wrap" style="max-height:230px;">
      <table>
        <thead><tr><th>示唆タイプ</th><th>日数</th><th>期待度</th><th>平均差枚</th><th>プラス率</th></tr></thead>
        <tbody>${rows || '<tr><td colspan="5" style="color:var(--muted);">X/LINE投稿データ蓄積中</td></tr>'}</tbody>
      </table>
    </div>
  `;
}

function renderFeed() {
  const xCount = ((DATA.x_summary && DATA.x_summary.latest_posts) || []).length;
  const lCount = (DE.latest_line_messages || []).length;
  document.getElementById('feed-tabs').innerHTML = `
    <button type="button" class="tab-btn ${activeFeedTab === 'X' ? 'active' : ''}" data-feed="X">𝕏 参考X最新（${xCount}件）</button>
    <button type="button" class="tab-btn ${activeFeedTab === 'LINE' ? 'active' : ''}" data-feed="LINE">💬 公式LINE最新（${lCount}件）</button>
  `;
  document.querySelectorAll('[data-feed]').forEach(btn => {
    btn.addEventListener('click', () => { activeFeedTab = btn.dataset.feed; renderFeed(); });
  });

  const el = document.getElementById('x-posts-list');
  if (activeFeedTab === 'X') {
    const posts = (DATA.x_summary && DATA.x_summary.latest_posts) || [];
    if (!posts.length) {
      el.innerHTML = '<div style="font-size:0.8rem;color:var(--muted);padding:10px;">まだ参考X（@bugten_maruhan / @nasp_kyk）の投稿が登録されていません。上のドロワーまたはLINE Botから反映できます。</div>';
      return;
    }
    el.innerHTML = `<div style="max-height:310px;overflow-y:auto;">` + posts.map(p => {
      const isMgr = p.is_manager || p.is_urajima;
      const isAnalyst = !isMgr && (String(p.author_name || '').includes('ナスP') || String(p.post_url || '').includes('nasp_kyk'));
      const cls = isMgr ? 'urajima' : (isAnalyst ? 'analyst' : '');
      const authorBadge = isMgr
        ? `🍆 <b>${esc(p.author_name || 'ナスノ店長 (@bugten_maruhan)')}</b>`
        : (isAnalyst ? `🐦 <b>${esc(p.author_name || 'ナスP (@nasp_kyk)')}</b>` : esc(p.author_name || '参考X'));
      const hints = p.hints || {};
      const hintTags = [
        ...(hints.machines || []).map(h => `<span class="tag tag-gold">${esc(h.target)}</span>`),
        ...(hints.keywords || []).slice(0, 4).map(k => `<span class="tag">${esc(k)}</span>`)
      ].join('');
      return `
        <div class="x-post ${cls}">
          <div class="x-meta">
            <span>${authorBadge}</span>
            <span>${esc(p.posted_at)} ${p.post_url ? `<a class="inline-link" href="${esc(p.post_url)}" target="_blank" rel="noopener">↗</a>` : ''}</span>
          </div>
          <div class="x-body">${esc(p.content)}</div>
          ${hintTags ? `<div style="margin-top:5px;">${hintTags}</div>` : ''}
        </div>
      `;
    }).join('') + `</div>`;
  } else {
    const msgs = DE.latest_line_messages || [];
    if (!msgs.length) {
      el.innerHTML = '<div style="font-size:0.8rem;color:var(--muted);padding:10px;">まだ公式LINE配信が登録されていません。</div>';
      return;
    }
    el.innerHTML = `<div style="max-height:310px;overflow-y:auto;">` + msgs.map(l => `
      <div class="x-post line-msg">
        <div class="x-meta">
          <span>💬 <b>公式LINE</b>（${l.is_morning ? '朝配信→当日対象' : '夜配信→翌日対象'}: <b>${esc(l.target_date)}</b>）</span>
          <span>${esc(l.sent_date)} ${esc(l.sent_time)}</span>
        </div>
        <div class="x-body">${esc(l.content)}</div>
      </div>
    `).join('') + `</div>`;
  }
}

const ALL_HALL_MERGED = (() => {
  const existingDates = new Set((DATA.recent_daily || []).map(d => d.date));
  const minDate = (DATA.recent_daily || []).length
    ? DATA.recent_daily[DATA.recent_daily.length - 1].date
    : (DATA.era_start_date || '2025-12-01');
  const merged = (DATA.recent_daily || []).map(d => ({ ...d, _closed: false }));
  CLOSED_DAYS.forEach(c => {
    if (!c || !c.date || existingDates.has(c.date)) return;
    if (c.date >= minDate && c.date <= DATA.target_date) {
      merged.push({
        date: c.date,
        dow: dowOfDate(c.date),
        _closed: true,
        closed_reason: c.reason || '店休日'
      });
    }
  });
  merged.sort((a, b) => String(b.date).localeCompare(String(a.date)));
  return merged;
})();

const HALL_MONTHS = Array.from(new Set(ALL_HALL_MERGED.map(d => String(d.date || '').slice(0, 7)).filter(Boolean))).sort().reverse();

function renderHistoryTable() {
  const sel = document.getElementById('hall-period-sel');
  if (sel && !sel.dataset.init) {
    sel.innerHTML = [
      `<option value="recent30">直近30日</option>`,
      `<option value="all">全期間（全${ALL_HALL_MERGED.length}日）</option>`,
      ...HALL_MONTHS.map(ym => {
        const cnt = ALL_HALL_MERGED.filter(d => String(d.date || '').startsWith(ym + '-')).length;
        return `<option value="${esc(ym)}">${esc(fmtMonthLabel(ym))}（${cnt}日）</option>`;
      })
    ].join('');
    sel.value = hallPeriod;
    sel.dataset.init = '1';
    sel.addEventListener('change', () => {
      hallPeriod = sel.value;
      renderHistoryTable();
    });
  }
  const focusBtn = document.getElementById('btn-hall-focus-only');
  if (focusBtn && !focusBtn.dataset.init) {
    focusBtn.dataset.init = '1';
    focusBtn.addEventListener('click', () => {
      hallFocusOnly = !hallFocusOnly;
      focusBtn.classList.toggle('active', hallFocusOnly);
      renderHistoryTable();
    });
  }

  let list = hallPeriod === 'recent30'
    ? ALL_HALL_MERGED.slice(0, 30)
    : (hallPeriod === 'all' ? ALL_HALL_MERGED : ALL_HALL_MERGED.filter(d => String(d.date || '').startsWith(hallPeriod + '-')));
  if (hallFocusOnly) {
    list = list.filter(d => d.has_focus_hit);
  }

  const badge = document.getElementById('hall-count-badge');
  if (badge) badge.textContent = `表示 ${list.length} / 全${ALL_HALL_MERGED.length}日`;

  document.getElementById('history-tbody').innerHTML = list.length ? list.map(d => {
    if (d._closed) {
      return `
        <tr class="closed-row">
          <td style="white-space:nowrap;">🛌 ${esc(d.date)} (${esc(d.dow)})</td>
          <td colspan="3"><span class="tag tag-closed">店休日</span> <span style="font-size:0.74rem;color:#a5b4fc;">営業なし・みんレポ更新休止</span></td>
          <td>${esc(d.closed_reason || '店休日')}</td>
          <td style="color:#a5b4fc;font-size:0.74rem;">正常スキップ</td>
        </tr>
      `;
    }
    return `
      <tr class="${d.has_focus_hit ? 'focus-row' : ''}">
        <td style="white-space:nowrap;">${d.has_focus_hit ? '★ ' : ''}${esc(d.date)} (${esc(d.dow)})</td>
        <td class="${d.total_diff > 0 ? 'pos' : 'neg'}">${fmtSigned(d.total_diff)}</td>
        <td class="${d.avg_diff > 0 ? 'pos' : 'neg'}">${fmtSigned(d.avg_diff)}</td>
        <td>${d.avg_games ? Number(d.avg_games).toLocaleString() + 'G' : '-'}</td>
        <td>${esc(d.raw_picks || '-')}</td>
        <td>${d.report_url ? `<a class="inline-link" href="${esc(d.report_url)}" target="_blank" rel="noopener">開く↗</a>` : '-'}</td>
      </tr>
    `;
  }).join('') : '<tr><td colspan="6" style="color:var(--muted);text-align:center;padding:14px;">該当条件のホール実績はありません</td></tr>';
}

renderHistoryTable();
renderVerdictCards();
renderCalendar7d();
renderExpSection();
renderTabs();
renderActiveMachine();
renderLearning();
renderSignalTable();
renderFeed();

// 7. Smartphone Cloud Update & LINE/X Submit Controls (active on HTTPS/Cloudflare Pages)
(function initCloudControls() {
  const isLocal = location.hostname === '127.0.0.1' || location.hostname === 'localhost' || location.protocol === 'file:';
  const drawer = document.getElementById('cloud-drawer');
  const statusBox = document.getElementById('cloud-status-box');
  const badge = document.getElementById('cloud-summary-badge');
  const btnQuickUpdate = document.getElementById('btn-quick-update');
  const btnUpdate = document.getElementById('btn-cloud-update');
  const btnStatus = document.getElementById('btn-cloud-status');
  const btnLine = document.getElementById('btn-line-submit');
  const btnX = document.getElementById('btn-x-submit');
  const btnClosed = document.getElementById('btn-closed-submit');
  const btnLogout = document.getElementById('btn-logout');
  const lineInput = document.getElementById('line-input-text');
  const xInput = document.getElementById('x-input-text');
  const closedDateInput = document.getElementById('closed-date-input');
  const closedReasonInput = document.getElementById('closed-reason-input');

  function setCloudStatus(text, state = 'idle', showReloadBtn = false) {
    if (!statusBox) return;
    statusBox.className = 'cloud-status' + (state === 'loading' ? ' st-loading' : (state === 'ok' ? ' st-ok' : (state === 'warn' ? ' st-warn' : (state === 'err' ? ' st-err' : ''))));
    if (showReloadBtn) {
      statusBox.innerHTML = `${esc(text)} <button type="button" class="btn btn-primary btn-xs" style="margin-left:6px;" onclick="location.reload()">再読み込み</button>`;
    } else {
      statusBox.textContent = text;
    }
  }

  if (!isLocal && btnLogout) btnLogout.style.display = 'inline-flex';
  const localBanner = document.getElementById('local-alert-banner');
  if (isLocal && localBanner) localBanner.style.display = 'flex';
  if (isLocal) {
    setCloudStatus('ローカル表示中。クラウド更新ボタンは公開URL（Cloudflare Pages）側で動作します。', 'warn');
  }

  let pollTimer = null;
  let pollStartedAt = 0;
  let trackedPrevRunId = null;

  function stopPolling() {
    if (pollTimer) {
      clearInterval(pollTimer);
      pollTimer = null;
    }
  }

  function startPolling(prevRunId = null) {
    stopPolling();
    pollStartedAt = Date.now();
    trackedPrevRunId = prevRunId;
    let ticks = 0;
    pollTimer = setInterval(() => {
      ticks += 1;
      fetchStatus(true, false);
      if (ticks >= 32) {
        stopPolling();
        setCloudStatus('⏳ 更新処理に時間がかかっています。「📡 更新状況を確認」または画面再読み込みで最新状態を確認してください。', 'warn', true);
      }
    }, 8000);
  }

  async function fetchStatus(autoReloadOnDone = false, manualTap = false) {
    if (isLocal) {
      if (manualTap) {
        setCloudStatus('ローカルプレビューではクラウドAPIは実行されません。Cloudflare Pages公開URLからご利用ください。', 'warn');
        showToast('⚠ ローカル表示中はクラウドAPIを利用できません', 'warn');
      }
      return;
    }
    if (manualTap) {
      setCloudStatus('📡 クラウド実行状況を確認中…', 'loading');
      if (btnStatus) { btnStatus.disabled = true; btnStatus.textContent = '⏳ 確認中…'; }
    }
    try {
      const r = await fetch('/api/update-status', { cache: 'no-store', credentials: 'same-origin' });
      const parsed = await safeReadJson(r);

      if (parsed.status === 401) {
        stopPolling();
        if (badge) badge.textContent = '🔒 要再ログイン ▾';
        setCloudStatus('🔒 ログインの有効期限が切れました。ページを再読み込みしてパスコードを再入力してください。', 'err', true);
        if (manualTap) showToast('🔒 ログイン期限切れ：再読み込みしてください', 'err');
        return;
      }
      if (!parsed.json) {
        stopPolling();
        const msg = `⚠ 状況取得エラー (HTTP ${parsed.status})：Cloudflare Pages Functions が応答していません（Functions配置・デプロイ設定を確認してください）。`;
        setCloudStatus(msg, 'err');
        if (manualTap) showToast(`⚠ 状況取得エラー (HTTP ${parsed.status})`, 'err');
        return;
      }
      const d = parsed.json;
      if (d.configured === false) {
        stopPolling();
        if (badge) badge.textContent = '⚙ 環境変数未設定 ▾';
        const msg = '⚠ ' + (d.message || 'Cloudflare Pages の環境変数 GITHUB_TOKEN が未設定です。');
        setCloudStatus(msg, 'warn');
        if (manualTap) showToast('⚠ Cloudflare Pages の環境変数 GITHUB_TOKEN が未設定です', 'warn', 6000);
        return;
      }
      if (!parsed.ok || d.ok === false) {
        stopPolling();
        if (badge) badge.textContent = '⚠ APIエラー ▾';
        const msg = `⚠ ${d.message || `状況取得エラー (HTTP ${d.status || parsed.status})`}`;
        setCloudStatus(msg, 'err');
        if (manualTap) showToast(msg, 'err', 6000);
        return;
      }

      const latest = (d.runs || [])[0];
      if (!latest) {
        setCloudStatus('まだクラウド実行履歴がありません。「🔄 今すぐ最新データへ更新」を押すと開始します。', 'idle');
        if (manualTap) showToast('ℹ️ まだ実行履歴がありません', 'info');
        return;
      }

      const ts = latest.updated_at ? new Date(latest.updated_at).toLocaleString('ja-JP') : '';
      const elapsedSec = pollStartedAt ? Math.max(1, Math.round((Date.now() - pollStartedAt) / 1000)) : 0;
      const isNewRun = !autoReloadOnDone
        || (trackedPrevRunId !== null && latest.id !== trackedPrevRunId)
        || (pollStartedAt > 0 && Date.parse(latest.created_at || '') >= pollStartedAt - 15000);

      if (latest.status === 'queued' || latest.status === 'in_progress') {
        if (badge) badge.textContent = '⏳ クラウド更新中...';
        const elTxt = elapsedSec > 0 ? `・経過${elapsedSec}秒` : '';
        setCloudStatus(`⏳ クラウド更新を実行中です（状態: ${latest.status}${elTxt} / ${ts}）… 完了後に自動で再読み込みします。`, 'loading');
        if (manualTap) showToast('⏳ クラウド更新を実行中です', 'info');
      } else if (latest.status === 'completed') {
        if (autoReloadOnDone && !isNewRun) {
          setCloudStatus(`🚀 GitHub Actions の起動を待機中（経過${elapsedSec}秒）… まもなく実行が始まります。`, 'loading');
          return;
        }
        if (badge) badge.textContent = latest.conclusion === 'success' ? '✅ 最新反映済 ▾' : '⚠ 要確認 ▾';
        if (autoReloadOnDone && latest.conclusion === 'success') {
          stopPolling();
          setCloudStatus('✅ 更新が完了しました！Cloudflare Pages反映のため最新画面を再読み込みします…', 'ok', true);
          showToast('✅ 更新完了！最新画面を再読み込みします', 'ok', 5000);
          setTimeout(() => location.reload(), 4000);
        } else if (autoReloadOnDone && latest.conclusion && latest.conclusion !== 'success') {
          stopPolling();
          const failMsg = `⚠ クラウド更新が失敗しました（結果: ${latest.conclusion} / ${ts}）。GitHub Actionsログをご確認ください。`;
          setCloudStatus(failMsg, 'err');
          showToast(`⚠ クラウド更新失敗 (${latest.conclusion})`, 'err', 6000);
        } else {
          const okFlag = latest.conclusion === 'success';
          setCloudStatus(`直近クラウド実行: ${okFlag ? '✅ 成功' : '⚠ ' + latest.conclusion}（${ts}）`, okFlag ? 'ok' : 'warn');
          if (manualTap) showToast(okFlag ? `✅ 直近実行は成功済み（${ts}）` : `⚠ 直近実行: ${latest.conclusion}`, okFlag ? 'ok' : 'warn');
        }
      }
    } catch (e) {
      const msg = '⚠ 状況確認の通信エラー: ' + (e?.message || String(e));
      setCloudStatus(msg, 'err');
      if (manualTap) showToast(msg, 'err');
    } finally {
      if (manualTap && btnStatus) {
        btnStatus.disabled = false;
        btnStatus.textContent = '📡 更新状況を確認';
      }
    }
  }

  const origLabels = {
    update: btnUpdate ? btnUpdate.textContent : '🔄 今すぐ最新データへ更新',
    line_and_update: btnLine ? btnLine.textContent : '💬 公式LINEを反映して更新',
    x_and_update: btnX ? btnX.textContent : '𝕏 参考Xを反映して更新',
    closed_day_only: btnClosed ? btnClosed.textContent : '🛌 店休日を登録'
  };
  const btnByMode = {
    update: btnUpdate,
    line_and_update: btnLine,
    x_and_update: btnX,
    closed_day_only: btnClosed
  };

  function setButtonsBusy(busy, activeMode = '') {
    [btnUpdate, btnLine, btnX, btnClosed, btnQuickUpdate].forEach(b => { if (b) b.disabled = busy; });
    if (busy && btnByMode[activeMode]) {
      btnByMode[activeMode].textContent = '⏳ 送信中…';
    } else {
      Object.keys(btnByMode).forEach(m => {
        if (btnByMode[m]) btnByMode[m].textContent = origLabels[m];
      });
    }
    if (btnQuickUpdate) btnQuickUpdate.textContent = busy ? '⏳ 更新中…' : '🔄 データ更新';
  }

  async function triggerCloud(mode) {
    if (drawer && !drawer.open) drawer.open = true;
    if (isLocal) {
      setCloudStatus('⚠ ローカルプレビューではクラウドAPIは実行されません。Cloudflare Pagesの公開URLからご利用ください。', 'warn');
      showToast('⚠ ローカル表示中は更新できません（公開URLで実行してください）', 'warn', 5000);
      return;
    }
    const lineText = mode === 'line_and_update' ? (lineInput.value || '').trim() : '';
    const xText = mode === 'x_and_update' ? (xInput.value || '').trim() : '';
    let closedDaysPayload = '';
    if (mode === 'line_and_update' && !lineText) {
      setCloudStatus('⚠ 反映したい公式LINEの文面を入力してください。', 'warn');
      showToast('⚠ 公式LINEの文面を入力してください', 'warn');
      if (lineInput) lineInput.focus();
      return;
    }
    if (mode === 'x_and_update' && !xText) {
      setCloudStatus('⚠ 反映したい参考X（@bugten_maruhan / @nasp_kyk）の投稿文面を入力してください。', 'warn');
      showToast('⚠ 参考Xの投稿文面を入力してください', 'warn');
      if (xInput) xInput.focus();
      return;
    }
    if (mode === 'closed_day_only') {
      const cDate = closedDateInput ? (closedDateInput.value || '').trim() : '';
      const cReason = closedReasonInput ? (closedReasonInput.value || '').trim() : '';
      if (!/^\\d{4}-\\d{2}-\\d{2}$/.test(cDate)) {
        setCloudStatus('⚠ 登録する店休日の日付を選択してください。', 'warn');
        showToast('⚠ 店休日の日付を選択してください', 'warn');
        if (closedDateInput) closedDateInput.focus();
        return;
      }
      closedDaysPayload = JSON.stringify({
        action: 'add',
        items: [{ date: cDate, reason: cReason ? `手動登録（${cReason}）` : '手動登録', source: 'manual' }]
      });
    }

    setButtonsBusy(true, mode);
    setCloudStatus('📡 クラウド更新をリクエスト中…（応答をお待ちください）', 'loading');
    showToast('📡 クラウド更新をリクエスト中…', 'info', 3000);
    if (statusBox) statusBox.scrollIntoView({ behavior: 'smooth', block: 'nearest' });

    try {
      const r = await fetch('/api/trigger-update', {
        method: 'POST',
        credentials: 'same-origin',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ mode, line_text: lineText, x_text: xText, closed_days: closedDaysPayload })
      });
      const parsed = await safeReadJson(r);

      if (parsed.status === 401) {
        if (badge) badge.textContent = '🔒 要再ログイン ▾';
        setCloudStatus('🔒 ログインの有効期限が切れました。ページを再読み込みしてパスコードを再入力してください。', 'err', true);
        showToast('🔒 ログイン期限切れ：ページを再読み込みしてください', 'err', 6000);
        return;
      }
      if (!parsed.json) {
        const msg = `⚠ サーバー応答エラー (HTTP ${parsed.status})：/api/trigger-update が JSON を返しませんでした（Cloudflare Pages Functions のデプロイ状態を確認してください）。`;
        setCloudStatus(msg, 'err');
        showToast(`⚠ 更新APIエラー (HTTP ${parsed.status})`, 'err', 6000);
        return;
      }

      const d = parsed.json;
      if (parsed.ok && d.ok) {
        setCloudStatus('🚀 ' + (d.message || 'クラウド更新を開始しました（約60〜120秒後に反映されます）。'), 'loading');
        showToast('🚀 クラウド更新を開始しました！（約60〜120秒後に自動反映）', 'ok', 5000);
        if (mode === 'line_and_update' && lineInput) lineInput.value = '';
        if (mode === 'x_and_update' && xInput) xInput.value = '';
        if (mode === 'closed_day_only') {
          if (closedDateInput) closedDateInput.value = '';
          if (closedReasonInput) closedReasonInput.value = '';
        }
        if (badge) badge.textContent = '⏳ クラウド更新中...';
        startPolling(typeof d.prev_run_id === 'number' ? d.prev_run_id : null);
      } else if (parsed.status === 429 && d.already_running) {
        setCloudStatus('⏳ ' + (d.message || '現在クラウド更新を実行中です。完了までお待ちください。'), 'loading');
        showToast('⏳ 現在クラウド更新を実行中です（完了監視中）', 'warn', 4500);
        if (badge) badge.textContent = '⏳ クラウド更新中...';
        startPolling(null);
      } else {
        const missingHint = Array.isArray(d.missing_env) && d.missing_env.length ? ` [未設定: ${d.missing_env.join(', ')}]` : '';
        const errMsg = `⚠ ${d.message || `更新エラー (HTTP ${parsed.status})`}${missingHint}`;
        setCloudStatus(errMsg, parsed.status === 429 ? 'warn' : 'err');
        showToast(errMsg, parsed.status === 429 ? 'warn' : 'err', 6500);
      }
    } catch (e) {
      const msg = '⚠ 通信エラー（オフラインまたは接続タイムアウト）: ' + (e?.message || String(e));
      setCloudStatus(msg, 'err');
      showToast(msg, 'err', 6000);
    } finally {
      setButtonsBusy(false);
    }
  }

  if (btnQuickUpdate) {
    btnQuickUpdate.addEventListener('click', () => {
      if (drawer) {
        drawer.open = true;
        drawer.scrollIntoView({ behavior: 'smooth', block: 'start' });
      }
      triggerCloud('update');
    });
  }
  if (btnUpdate) btnUpdate.addEventListener('click', () => triggerCloud('update'));
  if (btnLine) btnLine.addEventListener('click', () => triggerCloud('line_and_update'));
  if (btnX) btnX.addEventListener('click', () => triggerCloud('x_and_update'));
  if (btnClosed) btnClosed.addEventListener('click', () => triggerCloud('closed_day_only'));
  if (btnStatus) btnStatus.addEventListener('click', () => fetchStatus(false, true));
  if (drawer) drawer.addEventListener('toggle', () => { if (drawer.open) fetchStatus(false, false); });
  document.querySelectorAll('[data-qtag]').forEach(btn => {
    btn.addEventListener('click', () => {
      if (!lineInput) return;
      const cur = lineInput.value.trim();
      lineInput.value = cur ? `${cur}\\n${btn.dataset.qtag}` : btn.dataset.qtag;
      lineInput.focus();
    });
  });
})();

// 8. AI Strategy Meeting Chat & Cloud Strategy Note Saver
(function initAiStrategyChat() {
  const isLocal = location.hostname === '127.0.0.1' || location.hostname === 'localhost' || location.protocol === 'file:';
  const STORAGE_KEY = 'maruhan_keyaki_ai_strategy_chat_v1';
  const logEl = document.getElementById('ai-chat-log');
  const inputEl = document.getElementById('ai-chat-input');
  const sendBtn = document.getElementById('btn-ai-send');
  const clearBtn = document.getElementById('btn-ai-clear');
  const statusEl = document.getElementById('ai-chat-status');
  const notesListEl = document.getElementById('ai-notes-list');
  const notesCountEl = document.getElementById('ai-notes-count');
  const directNoteInput = document.getElementById('direct-note-input');
  const directNoteBtn = document.getElementById('btn-direct-note-save');
  if (!logEl || !inputEl || !sendBtn) return;

  function setAiStatus(text, state = 'idle', showReload = false) {
    if (!statusEl) return;
    statusEl.className = 'cloud-status' + (state === 'loading' ? ' st-loading' : (state === 'ok' ? ' st-ok' : (state === 'warn' ? ' st-warn' : (state === 'err' ? ' st-err' : ''))));
    if (showReload) {
      statusEl.innerHTML = `${esc(text)} <button type="button" class="btn btn-primary btn-xs" style="margin-left:6px;" onclick="location.reload()">再読み込み</button>`;
    } else {
      statusEl.textContent = text;
    }
  }

  function loadMessages() {
    try {
      const raw = localStorage.getItem(STORAGE_KEY);
      const arr = raw ? JSON.parse(raw) : [];
      return Array.isArray(arr) ? arr : [];
    } catch {
      return [];
    }
  }
  function saveMessages(msgs) {
    try {
      localStorage.setItem(STORAGE_KEY, JSON.stringify(msgs.slice(-30)));
    } catch {}
  }

  let messages = loadMessages();

  function renderSavedNotes() {
    const notes = Array.isArray(DATA.user_notes) ? DATA.user_notes : [];
    if (notesCountEl) notesCountEl.textContent = `登録済 ${notes.length} 件`;
    if (!notesListEl) return;
    if (!notes.length) {
      notesListEl.innerHTML = '<div style="font-size:0.75rem;color:var(--muted);">まだクラウド保存された考察メモはありません。AI回答の「📌 参考メモとしてクラウド保存」または上の入力欄・LINE（メモ：〜）から追加できます。</div>';
      return;
    }
    notesListEl.innerHTML = notes.slice(0, 12).map(n => `
      <div class="ai-note-item">
        <div class="ai-note-meta">${esc(n.created_at || '-')} ／ ${n.source === 'line' ? '💬 LINE' : '🖥️ ダッシュボード'}</div>
        <div>${esc(n.text)}</div>
      </div>
    `).join('');
  }

  async function saveNoteToCloud(noteText, triggerBtn) {
    const clean = String(noteText || '').trim();
    if (!clean) {
      setAiStatus('⚠ 保存する考察メモを入力してください。', 'warn');
      showToast('⚠ 保存する考察メモを入力してください', 'warn');
      return false;
    }
    if (isLocal) {
      setAiStatus('⚠ ローカル表示中はクラウド保存APIが動きません。Cloudflare Pages 公開URLからお試しください。', 'warn');
      showToast('⚠ ローカル表示中は保存できません', 'warn');
      return false;
    }
    const origTxt = triggerBtn ? triggerBtn.textContent : '';
    if (triggerBtn) { triggerBtn.disabled = true; triggerBtn.textContent = '⏳ 保存中…'; }
    setAiStatus('📌 考察メモをクラウドへ保存リクエスト中…', 'loading');
    showToast('📌 考察メモを保存中…', 'info', 2500);
    try {
      const r = await fetch('/api/trigger-update', {
        method: 'POST',
        credentials: 'same-origin',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ mode: 'save_note', note_text: clean.slice(0, 900) })
      });
      const parsed = await safeReadJson(r);
      if (parsed.status === 401) {
        setAiStatus('🔒 ログインの有効期限が切れました。再読み込みしてログインしてください。', 'err', true);
        showToast('🔒 ログイン期限切れ：再読み込みしてください', 'err');
        if (triggerBtn) { triggerBtn.disabled = false; triggerBtn.textContent = origTxt; }
        return false;
      }
      const d = parsed.json || {};
      if (parsed.ok && d.ok) {
        setAiStatus('✅ ' + (d.message || '考察メモをクラウド保存しました（約30〜60秒後に反映されます）。'), 'ok');
        showToast('✅ 考察メモをクラウド保存しました', 'ok');
        if (triggerBtn && triggerBtn.classList.contains('ai-pin-btn')) {
          triggerBtn.textContent = '✅ クラウド保存済';
        } else if (triggerBtn) {
          triggerBtn.textContent = origTxt;
          triggerBtn.disabled = false;
        }
        return true;
      }
      const errMsg = `⚠ メモ保存エラー (HTTP ${parsed.status}): ${d.message || '保存に失敗しました'}`;
      setAiStatus(errMsg, 'err');
      showToast(errMsg, 'err', 6000);
      if (triggerBtn) { triggerBtn.disabled = false; triggerBtn.textContent = origTxt; }
      return false;
    } catch (e) {
      const errMsg = '⚠ 通信エラー: ' + (e?.message || String(e));
      setAiStatus(errMsg, 'err');
      showToast(errMsg, 'err');
      if (triggerBtn) { triggerBtn.disabled = false; triggerBtn.textContent = origTxt; }
      return false;
    }
  }

  function renderChat() {
    if (!messages.length) {
      logEl.innerHTML = '<div class="ai-chat-empty">上のワンタップ質問ボタンを押すか、気になる台番・仮説を入力して送信してください。<br>最新のみんレポ数値・参考X（@bugten_maruhan/@nasp_kyk）・店休日・保存済みメモを踏まえて回答します。</div>';
      return;
    }
    logEl.innerHTML = messages.map((m, idx) => {
      const isAi = m.role === 'assistant';
      const metaLeft = isAi
        ? `🤖 AI参謀${m.model ? ' (' + esc(m.model) + ')' : ''}${m.ts ? ' · ' + esc(m.ts) : ''}`
        : `👤 あなた${m.ts ? ' · ' + esc(m.ts) : ''}`;
      const pinBtn = isAi
        ? `<button type="button" class="ai-pin-btn" data-pin-idx="${idx}" ${m.pinned ? 'disabled' : ''}>${m.pinned ? '✅ クラウド保存済' : '📌 次回予想の参考メモとしてクラウド保存'}</button>`
        : '';
      return `
        <div class="ai-msg ${isAi ? 'assistant' : 'user'}">
          <div class="ai-msg-meta"><span>${metaLeft}</span>${pinBtn}</div>
          <div class="ai-bubble">${esc(m.text)}</div>
        </div>
      `;
    }).join('');
    logEl.scrollTop = logEl.scrollHeight;

    logEl.querySelectorAll('[data-pin-idx]').forEach(btn => {
      btn.addEventListener('click', async () => {
        const i = Number(btn.dataset.pinIdx);
        const aiMsg = messages[i];
        if (!aiMsg) return;
        const prevUser = i > 0 && messages[i - 1].role === 'user' ? messages[i - 1].text : '';
        const summary = prevUser
          ? `Q:${prevUser.slice(0, 120)} => 要点:${aiMsg.text.replace(/\\s+/g, ' ').slice(0, 500)}`
          : aiMsg.text.replace(/\\s+/g, ' ').slice(0, 600);
        const ok = await saveNoteToCloud(summary, btn);
        if (ok) {
          messages[i].pinned = true;
          saveMessages(messages);
        }
      });
    });
  }

  async function sendQuestion(qText) {
    const q = String(qText || '').trim();
    if (!q) {
      setAiStatus('⚠ 質問または仮説を入力してください。', 'warn');
      showToast('⚠ 質問を入力してください', 'warn');
      inputEl.focus();
      return;
    }
    if (isLocal) {
      setAiStatus(`⚠ ローカル表示中は /api/discuss が動作しません。Cloudflare Pages 公開URL（${DATA.cloudflare_pages_url}/）からご利用ください。`, 'warn');
      showToast('⚠ ローカル表示中はAIチャットを利用できません', 'warn');
      return;
    }
    const nowStr = new Date().toLocaleTimeString('ja-JP', { hour: '2-digit', minute: '2-digit' });
    const historyForApi = messages.slice(-6).map(m => ({ role: m.role, text: m.text }));
    messages.push({ role: 'user', text: q, ts: nowStr });
    saveMessages(messages);
    renderChat();
    inputEl.value = '';
    sendBtn.disabled = true;
    sendBtn.textContent = '⏳ 分析中…';
    setAiStatus('🤖 最新データ（みんレポ・参考X/LINE・店休日・考察メモ）を参照して分析中…', 'loading');

    try {
      const r = await fetch('/api/discuss', {
        method: 'POST',
        credentials: 'same-origin',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ question: q, history: historyForApi })
      });
      const parsed = await safeReadJson(r);
      if (parsed.status === 401) {
        setAiStatus('🔒 ログインの有効期限が切れました。再読み込みしてログインしてください。', 'err', true);
        showToast('🔒 ログイン期限切れ：再読み込みしてください', 'err');
        return;
      }
      const d = parsed.json || {};
      if (parsed.ok && d.ok && d.answer) {
        const ansTs = new Date().toLocaleTimeString('ja-JP', { hour: '2-digit', minute: '2-digit' });
        messages.push({ role: 'assistant', text: d.answer, model: d.model || '', ts: ansTs, pinned: false });
        saveMessages(messages);
        renderChat();
        const cs = d.context_summary || {};
        setAiStatus(`✅ 回答完了（モデル: ${d.model || '-'} ／ 実績:${cs.hall_latest_date || '-'} ／ 保存メモ:${cs.notes_count ?? 0}件参照）`, 'ok');
      } else {
        const errDetail = d.detail ? `（${d.detail}）` : '';
        const errMsg = `⚠ AI回答エラー (HTTP ${parsed.status}): ${d.message || '応答に失敗しました'}${errDetail}`;
        setAiStatus(errMsg, 'err');
        showToast(errMsg, 'err', 6000);
      }
    } catch (e) {
      const errMsg = '⚠ 通信エラー: ' + (e?.message || String(e));
      setAiStatus(errMsg, 'err');
      showToast(errMsg, 'err');
    } finally {
      sendBtn.disabled = false;
      sendBtn.textContent = '送信 ▶';
    }
  }

  sendBtn.addEventListener('click', () => sendQuestion(inputEl.value));
  inputEl.addEventListener('keydown', (e) => {
    if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') {
      e.preventDefault();
      sendQuestion(inputEl.value);
    }
  });
  document.querySelectorAll('[data-ai-q]').forEach(btn => {
    btn.addEventListener('click', () => sendQuestion(btn.dataset.aiQ));
  });
  if (clearBtn) {
    clearBtn.addEventListener('click', () => {
      messages = [];
      saveMessages(messages);
      renderChat();
      setAiStatus('会話履歴をクリアしました。', 'idle');
      showToast('🗑️ 会話履歴をクリアしました', 'info', 2500);
    });
  }
  if (directNoteBtn && directNoteInput) {
    directNoteBtn.addEventListener('click', async () => {
      const ok = await saveNoteToCloud(directNoteInput.value, directNoteBtn);
      if (ok) {
        directNoteInput.value = '';
        directNoteBtn.disabled = false;
      }
    });
  }

  renderSavedNotes();
  renderChat();
})();
</script>
</body>
</html>
HTML

out_path = File.join(WEB_DIR, "index.html")
File.write(out_path, html)
puts JSON.pretty_generate({ status: "ok", dashboard_path: out_path, bytes: html.bytesize, ai_context_path: ai_context_path, ai_context_bytes: File.size(ai_context_path) })
