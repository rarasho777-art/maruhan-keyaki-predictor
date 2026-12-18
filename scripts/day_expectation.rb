#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "date"
require "open3"
require "fileutils"
require_relative "machine_helper"

ROOT = File.expand_path("..", __dir__)
DATA_DIR = File.join(ROOT, "data")
DB_PATH = File.join(DATA_DIR, "history.sqlite3")
CLOSED_DAYS_PATH = File.join(DATA_DIR, "closed_days.json")
USER_NOTES_PATH = File.join(DATA_DIR, "user_notes.txt")
CONFIG = JSON.parse(File.read(File.join(ROOT, "config.json"), encoding: "UTF-8"))

ERA_START = CONFIG["era_start_date"] || "2026-09-01"
ERA_SHORT = ERA_START.slice(5, 5).tr("-", "/").sub(/\A0/, "").gsub("/0", "/")
TARGET_DATE = ARGV[0] ? Date.parse(ARGV[0]) : Date.today
DOW_JP = %w[日 月 火 水 木 金 土].freeze

USER_NOTES = begin
  if File.exist?(USER_NOTES_PATH)
    list = []
    File.read(USER_NOTES_PATH, encoding: "UTF-8").encode("UTF-8", invalid: :replace, undef: :replace, replace: "").each_line do |raw_line|
      line = raw_line.strip
      next if line.empty? || line.start_with?("#")
      if line =~ /\A\[(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2})\]\s+\[([^\]]+)\]\s+(.+)\z/
        list << { date: Regexp.last_match(1), created_at: "#{Regexp.last_match(1)} #{Regexp.last_match(2)}", source: Regexp.last_match(3), text: Regexp.last_match(4).strip }
      else
        list << { date: nil, created_at: "", source: "note", text: line }
      end
    end
    list.last(25).reverse
  else
    []
  end
rescue StandardError
  []
end
RECENT_USER_NOTES = USER_NOTES.select do |n|
  next false if n[:date].nil?
  begin
    (TARGET_DATE - Date.parse(n[:date])).to_i.between?(0, 7)
  rescue ArgumentError
    false
  end
end

CLOSED_DAYS_LIST = begin
  if File.exist?(CLOSED_DAYS_PATH)
    parsed = JSON.parse(File.read(CLOSED_DAYS_PATH, encoding: "UTF-8"))
    Array(parsed["closed_days"]).select { |c| c.is_a?(Hash) && c["date"].to_s =~ /\A\d{4}-\d{2}-\d{2}\z/ }.sort_by { |c| c["date"] }
  else
    []
  end
rescue StandardError
  []
end
CLOSED_DAYS_MAP = CLOSED_DAYS_LIST.each_with_object({}) { |c, h| h[c["date"]] = c }

def query_json(sql)
  stdout, stderr, status = Open3.capture3("sqlite3", "-json", DB_PATH, sql)
  unless status.success?
    warn "SQLite query error: #{stderr}"
    exit 1
  end
  return [] if stdout.strip.empty?
  JSON.parse(stdout)
end

def clamp(x, lo, hi)
  [[x, hi].min, lo].max
end

def fmt_medals(val)
  return "-" if val.nil?
  "#{val >= 0 ? '+' : ''}#{val}枚"
end

def verdict_for_score(score)
  case score
  when 68..100
    ["GO", "🔥 勝負日（GO）", "過去#{ERA_SHORT}〜実測で明確に強い狙い日。上位台番で積極的に攻めたい1日。"]
  when 54...68
    ["PLAY", "✅ 厳選狙い（PLAY）", "戦える水準。本命1〜3位の根拠が明確な台番に絞って勝負推奨。"]
  when 42...54
    ["CAUTION", "⚠️ 慎重・様子見（CAUTION）", "過去実測上は中立〜やや弱め。小役優秀不発や強いX示唆がある場合のみ軽めに。"]
  else
    ["SKIP", "🛑 見送り推奨（SKIP）", "過去#{ERA_SHORT}〜実測で回収傾向が強い日。無理に打たず温存を推奨。"]
  end
end

daily = query_json("SELECT * FROM daily_results WHERE date >= '#{ERA_START}' ORDER BY date ASC;")
picks = query_json("SELECT * FROM daily_picks WHERE date >= '#{ERA_START}' ORDER BY date ASC;")
unit_rows = begin
  query_json("SELECT * FROM unit_daily_results WHERE date >= '#{ERA_START}' ORDER BY date ASC;")
rescue SystemExit
  []
end
x_posts = query_json("SELECT * FROM x_posts WHERE posted_at >= '#{ERA_START}' ORDER BY posted_at DESC;")
line_msgs = begin
  query_json("SELECT * FROM line_messages WHERE sent_date >= '#{ERA_START}' ORDER BY sent_date DESC, sent_time DESC;")
rescue StandardError, SystemExit
  []
end

focus_names = MachineHelper.discover_focus_machines(unit_rows, picks, CONFIG)
focus_set = focus_names.each_with_object({}) { |n, h| h[n] = true }

daily_dates = daily.map { |d| d["date"] }

# Detect post-closed-day (店休明け)
post_closed_dates = {}
daily_dates.each_cons(2) do |d_prev, d_curr|
  gap = (Date.parse(d_curr) - Date.parse(d_prev)).to_i
  post_closed_dates[d_curr] = true if gap >= 2
end
CLOSED_DAYS_LIST.each do |c|
  next_ds = (Date.parse(c["date"]) + 1).strftime("%Y-%m-%d")
  post_closed_dates[next_ds] = true
end

# Aggregate per-unit rows by date & normalized machine name
unit_by_date_machine = Hash.new { |h, k| h[k] = Hash.new { |h2, k2| h2[k2] = [] } }
unit_rows.each do |r|
  mn = MachineHelper.normalize_machine_name(r["machine_name"])
  next unless focus_set[mn]
  unit_by_date_machine[r["date"]][mn] << r
end

# Group X posts by posted date (previous day's post targets next day!)
manager_posts = x_posts.select { |p| p["is_urajima"].to_i == 1 }
x_by_prev_date = Hash.new { |h, k| h[k] = [] }
x_posts.each { |p| x_by_prev_date[p["posted_at"].to_s[0, 10]] << p }

# Group store LINE broadcasts by target_date
line_by_target_date = Hash.new { |h, k| h[k] = [] }
line_msgs.each do |l|
  td = l["target_date"].to_s
  if td.empty?
    hr = l["sent_time"].to_s.split(":")[0].to_i
    sd_str = l["sent_date"].to_s[0, 10]
    td = begin
           hr < 12 ? sd_str : (Date.parse(sd_str) + 1).strftime("%Y-%m-%d")
         rescue ArgumentError
           sd_str
         end
  end
  line_by_target_date[td] << l
end

# Build per-date combined metrics AND per-machine daily series
date_metrics = {}
machine_series = Hash.new { |h, k| h[k] = [] }
prev_comb_avg = nil
prev_m_avg = {}

daily.each do |d|
  dt = d["date"]
  d_obj = Date.parse(dt)
  ed = d_obj.day % 10
  is_zorome = (d_obj.month == d_obj.day) || (d_obj.day >= 11 && d_obj.day % 11 == 0)
  prev_ds = (d_obj - 1).strftime("%Y-%m-%d")
  prev_x = x_by_prev_date[prev_ds]
  t_line = line_by_target_date[dt]

  by_m_exact = {}
  focus_names.each do |mn|
    sub = unit_by_date_machine[dt][mn]
    next if sub.empty?
    avg_d = (sub.sum { |r| r["diff_medals"].to_f } / sub.size).round(1)
    avg_g = (sub.sum { |r| r["games"].to_f } / sub.size).round(0)
    high_cnt = sub.count { |r| r["is_high_est"].to_i == 1 }
    win_cnt = sub.count { |r| r["is_win"].to_i == 1 }
    is_m_rebound = !prev_m_avg[mn].nil? && prev_m_avg[mn] <= -200.0
    prev_m_avg[mn] = avg_d

    entry = {
      date: dt,
      dow: d["dow"],
      ending: ed,
      is_zorome: is_zorome,
      is_post_closed: post_closed_dates[dt] == true,
      is_rebound_day: is_m_rebound,
      units: sub.size,
      avg_diff: avg_d,
      total_diff: sub.sum { |r| r["diff_medals"].to_i },
      avg_games: avg_g,
      high_count: high_cnt,
      high_rate: (high_cnt.to_f / sub.size * 100).round(1),
      win_rate: (win_cnt.to_f / sub.size * 100).round(1),
      is_positive: avg_d > 0,
      prev_x: prev_x,
      target_line: t_line
    }
    by_m_exact[mn] = entry
    machine_series[mn] << entry
  end

  comb_entries = by_m_exact.values
  combined_avg_diff = comb_entries.empty? ? nil : (comb_entries.sum { |v| v[:avg_diff] } / comb_entries.size).round(1)
  combined_high_rate = comb_entries.empty? ? nil : (comb_entries.sum { |v| v[:high_rate] } / comb_entries.size).round(1)
  is_comb_rebound = !prev_comb_avg.nil? && prev_comb_avg <= -250.0
  prev_comb_avg = combined_avg_diff unless combined_avg_diff.nil?

  date_metrics[dt] = {
    date: dt,
    dow: d["dow"],
    ending: ed,
    is_zorome: is_zorome,
    hall_total_diff: d["total_diff"],
    hall_avg_diff: d["avg_diff"],
    hall_avg_games: d["avg_games"],
    hall_positive: !d["total_diff"].nil? && d["total_diff"].to_i > 0,
    is_post_closed: post_closed_dates[dt] == true,
    is_rebound_day: is_comb_rebound,
    has_unit_data: !comb_entries.empty?,
    focus_avg_diff: combined_avg_diff,
    focus_positive: !combined_avg_diff.nil? && combined_avg_diff > 0,
    focus_high_rate: combined_high_rate,
    prev_x: prev_x,
    target_line: t_line
  }
end

# Maruhan Mito Keyakidai X & LINE signal definitions (@bugten_maruhan & @nasp_kyk)
X_SIGNAL_DEFS = [
  { key: "x_zenshin", label: "店長X「全身全霊 / 充電完了」翌日", regex: /全身全霊|充電完了|Charging Complete/ },
  { key: "x_shindai", label: "店長X「新台入替 / 大型設備変更 / 増台」翌日", regex: /新台入替|大型設備変更|増台|積極導入/ },
  { key: "x_sumo_gunte", label: "店長X「ﾄﾞｽｺｲ✋ / 白軍手」翌日", regex: /ﾄﾞｽｺｲ|白軍手|新・旧どちらも良し/ },
  { key: "x_hanahana_jug", label: "参考X「ハナハナ / ジャグラー明言」翌日", regex: /ハナハナ|キンハナ|ニューキン|ドラハナ|スタハナ|ジャグラー|マイジャグ|ゴージャグ|ガールズ|🌺|🤡/ },
  { key: "x_nasp_narabi", label: "ナスP X「全台系 / 3台並び / 4台並び考察」翌日", regex: /全台系|3台並び|4台並び|仕掛け考察/ },
  { key: "x_anniv", label: "参考X「周年月間 / オススメ」翌日", regex: /周年月間|オススメ|Since2016/ }
].freeze

LINE_SIGNAL_DEFS = [
  { key: "line_morning", label: "公式LINE「朝7〜8時台配信(当日)」", proc: ->(ms) { ms.any? { |m| m["is_morning"].to_i == 1 } } },
  { key: "line_event", label: "公式LINE「全身全霊/新台入替/周年」", proc: ->(ms) { ms.any? { |m| m["content"].to_s.match?(/全身全霊|新台入替|大型設備変更|周年|抽選/i) } } },
  { key: "line_focus", label: "公式LINE「ハナハナ/ジャグラー/オススメ」", proc: ->(ms) { ms.any? { |m| m["content"].to_s.match?(/ハナハナ|キンハナ|ニューキン|ジャグラー|マイジャグ|オススメ/i) } } },
  { key: "line_any", label: "公式LINE配信あり(全体)", proc: ->(ms) { !ms.empty? } },
  { key: "line_none", label: "公式LINE配信なし", proc: ->(ms) { ms.empty? } }
].freeze

def summarize_combined_bucket(label, items)
  n_all = items.size
  hall_pos = items.count { |i| i[:hall_positive] }
  hall_pos_rate = n_all > 0 ? (hall_pos.to_f / n_all * 100).round(1) : 0.0
  hall_g = items.map { |i| i[:hall_avg_games] }.compact
  hall_avg_g = hall_g.empty? ? 0 : (hall_g.sum.to_f / hall_g.size).round(0)

  u_items = items.select { |i| i[:has_unit_data] }
  n_u = u_items.size
  focus_avg_d = n_u > 0 ? (u_items.sum { |i| i[:focus_avg_diff] } / n_u).round(1) : nil
  focus_pos_rate = n_u > 0 ? (u_items.count { |i| i[:focus_positive] }.to_f / n_u * 100).round(1) : nil
  focus_high_r = n_u > 0 ? (u_items.sum { |i| i[:focus_high_rate] } / n_u).round(1) : nil

  hall_score = (hall_pos_rate * 0.75) + clamp((hall_avg_g - 1800) / 80.0, -10.0, 22.0)
  if n_u > 0
    unit_score = 50.0 + clamp(focus_avg_d / 12.0, -35.0, 38.0) + (focus_pos_rate - 45.0) * 0.35 + (focus_high_r - 18.0) * 0.5
    w_u = n_u.to_f / (n_u + 3.0)
    comp_score = clamp((unit_score * w_u + hall_score * (1.0 - w_u)).round(1), 5.0, 98.0)
  else
    comp_score = clamp(hall_score.round(1), 5.0, 98.0)
  end

  {
    label: label,
    days_hall: n_all,
    days_unit: n_u,
    hall_pos_rate: hall_pos_rate,
    hall_avg_games: hall_avg_g,
    focus_avg_diff: focus_avg_d,
    focus_pos_rate: focus_pos_rate,
    focus_high_rate: focus_high_r,
    strength_score: comp_score
  }
end

def raw_machine_score(avg_d, pos_r, high_r, avg_g)
  50.0 + clamp(avg_d / 11.0, -34.0, 36.0) + (pos_r - 45.0) * 0.35 + (high_r - 16.0) * 0.55 + clamp((avg_g - 2600) / 350.0, -6.0, 8.0)
end

def summarize_machine_bucket(label, items, hall_fallback_bucket = nil)
  n = items.size
  if n > 0
    avg_d = (items.sum { |i| i[:avg_diff] } / n).round(1)
    pos_r = (items.count { |i| i[:is_positive] }.to_f / n * 100).round(1)
    high_r = (items.sum { |i| i[:high_rate] } / n).round(1)
    avg_g = (items.sum { |i| i[:avg_games] }.to_f / n).round(0)
    raw = raw_machine_score(avg_d, pos_r, high_r, avg_g)
    w_shrink = n.to_f / (n + 2.0)
    base_prior = hall_fallback_bucket ? hall_fallback_bucket[:strength_score].to_f : 50.0
    final_score = raw * w_shrink + base_prior * (1.0 - w_shrink)
  else
    avg_d = nil; pos_r = nil; high_r = nil; avg_g = 0
    final_score = hall_fallback_bucket ? hall_fallback_bucket[:strength_score].to_f : 50.0
  end

  {
    label: label,
    days: n,
    avg_diff: avg_d,
    pos_rate: pos_r,
    high_rate: high_r,
    avg_games: avg_g,
    strength_score: clamp(final_score.round(1), 5.0, 98.0),
    blended_with_hall: n < 3 && !hall_fallback_bucket.nil?
  }
end

# ---------- BUILD COMBINED STATS ----------
all_metrics = date_metrics.values
dow_buckets = DOW_JP.map { |dw| summarize_combined_bucket("#{dw}曜日", all_metrics.select { |m| m[:dow] == dw }).merge(dow: dw) }
ending_buckets = (0..9).map { |ed| summarize_combined_bucket("#{ed}のつく日", all_metrics.select { |m| m[:ending] == ed }).merge(ending: ed) }
special_buckets = {
  "post_closed" => summarize_combined_bucket("店休明け", all_metrics.select { |m| m[:is_post_closed] }),
  "rebound_after_loss" => summarize_combined_bucket("前日対象機種回収(-250枚以下)の翌日", all_metrics.select { |m| m[:is_rebound_day] }),
  "zorome" => summarize_combined_bucket("ゾロ目日", all_metrics.select { |m| m[:is_zorome] })
}

x_signal_stats_era = X_SIGNAL_DEFS.map do |sd|
  matched = all_metrics.select { |m| m[:prev_x].any? { |p| p["content"].to_s.match?(sd[:regex]) } }
  summarize_combined_bucket(sd[:label], matched).merge(key: sd[:key], source: "X")
end
x_next_bucket = summarize_combined_bucket("参考X投稿あり(全体)の翌日", all_metrics.select { |m| !m[:prev_x].empty? }).merge(key: "x_any_next", source: "X")
x_none_bucket = summarize_combined_bucket("参考X投稿なしの翌日", all_metrics.select { |m| m[:prev_x].empty? }).merge(key: "x_no_post", source: "X")
x_signal_stats_era << x_next_bucket << x_none_bucket

line_signal_stats_era = LINE_SIGNAL_DEFS.map do |ld|
  matched = all_metrics.select { |m| ld[:proc].call(m[:target_line]) }
  summarize_combined_bucket(ld[:label], matched).merge(key: ld[:key], source: "LINE")
end

combined_signals_by_key = (x_signal_stats_era + line_signal_stats_era).each_with_object({}) { |b, h| h[b[:key]] = b }

prev_ds_today = (TARGET_DATE - 1).strftime("%Y-%m-%d")
today_ds = TARGET_DATE.strftime("%Y-%m-%d")
prev_day_x_posts = x_by_prev_date[prev_ds_today] || []
has_prev_day_x_coverage = x_posts.any? { |p| p["posted_at"].to_s[0, 10] >= prev_ds_today }
today_line_msgs = line_by_target_date[today_ds] || []
has_line_coverage = line_msgs.any? { |l| l["sent_date"].to_s[0, 10] >= prev_ds_today }

# ---------- JUDGE COMBINED DATE ----------
def judge_combined_date(date_obj, dow_buckets, ending_buckets, special_buckets, latest_metrics, prev_day_x_posts, has_prev_day_x_coverage, today_line_msgs, has_line_coverage, signals_by_key)
  ds = date_obj.strftime("%Y-%m-%d")
  dw = DOW_JP[date_obj.wday]
  ed = date_obj.day % 10

  if (closed_info = CLOSED_DAYS_MAP[ds])
    reason = closed_info["reason"].to_s.empty? ? "店休日" : closed_info["reason"].to_s
    return {
      date: ds,
      dow: dw,
      ending: ed,
      score: nil,
      verdict: "CLOSED",
      verdict_jp: "🛌 店休日（営業なし）",
      advice: "本日は店休日のため営業・みんレポ更新はありません。翌営業日の店休明け傾向をご確認ください。",
      reasons: ["登録済み店休日（#{reason}）"],
      is_closed: true,
      closed_reason: reason,
      closed_source: closed_info["source"]
    }
  end

  is_zorome = (date_obj.month == date_obj.day) || (date_obj.day >= 11 && date_obj.day % 11 == 0)

  db = dow_buckets.find { |b| b[:dow] == dw }
  eb = ending_buckets.find { |b| b[:ending] == ed }

  score = eb[:strength_score] * 0.55 + db[:strength_score] * 0.45
  reasons = []
  reasons << "#{ed}のつく日（対象平均#{fmt_medals(eb[:focus_avg_diff])}・店舗勝率#{eb[:hall_pos_rate]}%・平均#{eb[:hall_avg_games]}G）"
  reasons << "#{dw}曜日（対象平均#{fmt_medals(db[:focus_avg_diff])}・店舗勝率#{db[:hall_pos_rate]}%・平均#{db[:hall_avg_games]}G）"

  special_note = (CONFIG["special_ending_notes"] || {})[ed.to_s]
  reasons << special_note if special_note

  prev_ds_cal = (date_obj - 1).strftime("%Y-%m-%d")
  if CLOSED_DAYS_MAP.key?(prev_ds_cal)
    pc = special_buckets["post_closed"]
    pc_avg = pc ? fmt_medals(pc[:focus_avg_diff]) : "-"
    reasons << "店休明け（前日 #{prev_ds_cal[5, 5].tr('-', '/')} 店休／過去店休明け平均#{pc_avg}）"
  end

  if is_zorome && special_buckets["zorome"][:strength_score] >= 55
    score += 5.0
    reasons << "ゾロ目日ボーナス（過去店舗勝率#{special_buckets['zorome'][:hall_pos_rate]}%）"
  end

  if latest_metrics && (date_obj - Date.parse(latest_metrics[:date])).to_i == 1
    if latest_metrics[:focus_avg_diff] && latest_metrics[:focus_avg_diff] <= -250.0
      rb = special_buckets["rebound_after_loss"]
      bonus = clamp((rb[:strength_score] - 48.0) * 0.30, -4.0, 10.0)
      score += bonus
      reasons << "前日対象機種回収(#{latest_metrics[:focus_avg_diff]}枚)の反動期待"
    elsif latest_metrics[:focus_avg_diff] && latest_metrics[:focus_avg_diff] >= 400.0
      score -= 5.0
      reasons << "前日対象機種大幅プラス(+#{latest_metrics[:focus_avg_diff]}枚)の反動注意"
    end
  end

  if date_obj == TARGET_DATE && has_prev_day_x_coverage && !prev_day_x_posts.empty?
    matched_defs = X_SIGNAL_DEFS.select { |sd| prev_day_x_posts.any? { |p| p["content"].to_s.match?(sd[:regex]) } }
    best_b = matched_defs.empty? ? signals_by_key["x_any_next"] : matched_defs.map { |sd| signals_by_key[sd[:key]] }.max_by { |b| b[:strength_score] }
    if best_b && best_b[:days_hall] >= 3
      dx = clamp(((best_b[:strength_score] - 50.0) * 0.25).round(1), -5.0, 10.0)
      score += dx
      reasons << "X検知【#{best_b[:label]}】（店舗勝率#{best_b[:hall_pos_rate]}%／#{dx >= 0 ? '+' : ''}#{dx}点）"
    elsif !matched_defs.empty?
      reasons << "X注目ワード検知【#{matched_defs.first[:label]}】（実績蓄積中）"
    end
  end

  if date_obj == TARGET_DATE && has_line_coverage
    if !today_line_msgs.empty?
      matched_ld = LINE_SIGNAL_DEFS.reject { |ld| ld[:key] == "line_none" }.select { |ld| ld[:proc].call(today_line_msgs) }
      best_l = matched_ld.map { |ld| signals_by_key[ld[:key]] }.max_by { |b| b[:strength_score] }
      if best_l && best_l[:days_hall] >= 3
        dl = clamp(((best_l[:strength_score] - 50.0) * 0.30).round(1), -4.0, 10.0)
        score += dl
        snippet = today_line_msgs.first["content"].to_s.lines.first.to_s.strip[0, 22]
        reasons << "LINE検知【#{best_l[:label]}】「#{snippet}」（過去店舗勝率#{best_l[:hall_pos_rate]}%／#{dl >= 0 ? '+' : ''}#{dl}点）"
      end
    end
  end

  if date_obj == TARGET_DATE && !RECENT_USER_NOTES.empty?
    n = RECENT_USER_NOTES.first
    reasons << "📝 考察メモ(#{n[:date][5, 5].tr('-', '/')}): #{n[:text][0, 38]}"
  end

  score = clamp(score.round(1), 5.0, 98.0)
  verdict, verdict_jp, advice = verdict_for_score(score)
  { date: ds, dow: dw, ending: ed, score: score, verdict: verdict, verdict_jp: verdict_jp, advice: advice, reasons: reasons }
end

# ---------- JUDGE PER-MACHINE DATE ----------
def judge_machine_date(date_obj, dow_b_list, ed_b_list, spec_b, latest_entry, prev_day_x_posts, has_prev_day_x_coverage, today_line_msgs, has_line_coverage, sig_by_key)
  ds = date_obj.strftime("%Y-%m-%d")
  dw = DOW_JP[date_obj.wday]
  ed = date_obj.day % 10

  if (closed_info = CLOSED_DAYS_MAP[ds])
    reason = closed_info["reason"].to_s.empty? ? "店休日" : closed_info["reason"].to_s
    return {
      date: ds,
      dow: dw,
      ending: ed,
      score: nil,
      verdict: "CLOSED",
      verdict_jp: "🛌 店休日（営業なし）",
      advice: "店休日のため稼働はありません（みんレポ更新休止）。翌営業日の店休明け傾向を確認してください。",
      reasons: ["登録済み店休日（#{reason}）"],
      is_closed: true,
      closed_reason: reason,
      closed_source: closed_info["source"]
    }
  end

  is_zorome = (date_obj.month == date_obj.day) || (date_obj.day >= 11 && date_obj.day % 11 == 0)
  db = dow_b_list.find { |b| b[:dow] == dw }
  eb = ed_b_list.find { |b| b[:ending] == ed }

  score = eb[:strength_score] * 0.55 + db[:strength_score] * 0.45
  reasons = []

  eb_tag = eb[:blended_with_hall] ? "※ホール傾向補完" : ""
  reasons << "#{ed}のつく日（平均#{fmt_medals(eb[:avg_diff])}・プラス率#{eb[:pos_rate] || '-'}%・#{eb[:days]}日#{eb_tag}）"

  db_tag = db[:blended_with_hall] ? "※ホール傾向補完" : ""
  reasons << "#{dw}曜日（平均#{fmt_medals(db[:avg_diff])}・プラス率#{db[:pos_rate] || '-'}%・#{db[:days]}日#{db_tag}）"

  prev_ds_cal = (date_obj - 1).strftime("%Y-%m-%d")
  if CLOSED_DAYS_MAP.key?(prev_ds_cal)
    pc = spec_b["post_closed"]
    reasons << "店休明け（前日 #{prev_ds_cal[5, 5].tr('-', '/')} 店休／当機種店休明け平均#{pc ? fmt_medals(pc[:avg_diff]) : '-'}）"
  end

  if is_zorome && spec_b["zorome"][:strength_score] >= 58
    score += 5.0
    reasons << "ゾロ目日ボーナス（過去平均#{fmt_medals(spec_b['zorome'][:avg_diff])}）"
  end

  if latest_entry && (date_obj - Date.parse(latest_entry[:date])).to_i == 1
    if latest_entry[:avg_diff] <= -200.0
      rb = spec_b["rebound_after_loss"]
      bonus = clamp((rb[:strength_score] - 50.0) * 0.25, -4.0, 9.0)
      score += bonus
      reasons << "前日当該機種回収(#{latest_entry[:avg_diff]}枚)の反動補正(#{bonus >= 0 ? '+' : ''}#{bonus.round(1)}点)"
    elsif latest_entry[:avg_diff] >= 400.0
      score -= 5.0
      reasons << "前日当該機種が大幅プラス(+#{latest_entry[:avg_diff]}枚)のため反動注意(-5.0点)"
    end
  end

  if date_obj == TARGET_DATE && has_prev_day_x_coverage && !prev_day_x_posts.empty?
    matched_defs = X_SIGNAL_DEFS.select { |sd| prev_day_x_posts.any? { |p| p["content"].to_s.match?(sd[:regex]) } }
    best_b = matched_defs.empty? ? sig_by_key["x_any_next"] : matched_defs.map { |sd| sig_by_key[sd[:key]] }.max_by { |b| b[:strength_score] }
    if best_b && best_b[:days] >= 2
      dx = clamp(((best_b[:strength_score] - 50.0) * 0.25).round(1), -5.0, 10.0)
      score += dx
      reasons << "X検知【#{best_b[:label]}】（当機種平均#{fmt_medals(best_b[:avg_diff])}／#{dx >= 0 ? '+' : ''}#{dx}点）"
    end
  end

  if date_obj == TARGET_DATE && has_line_coverage && !today_line_msgs.empty?
    matched_ld = LINE_SIGNAL_DEFS.reject { |ld| ld[:key] == "line_none" }.select { |ld| ld[:proc].call(today_line_msgs) }
    best_l = matched_ld.map { |ld| sig_by_key[ld[:key]] }.max_by { |b| b[:strength_score] }
    if best_l && best_l[:days] >= 2
      dl = clamp(((best_l[:strength_score] - 50.0) * 0.30).round(1), -4.0, 10.0)
      score += dl
      snippet = today_line_msgs.first["content"].to_s.lines.first.to_s.strip[0, 20]
      reasons << "LINE検知【#{best_l[:label]}】「#{snippet}」（当機種平均#{fmt_medals(best_l[:avg_diff])}／#{dl >= 0 ? '+' : ''}#{dl}点）"
    end
  end

  score = clamp(score.round(1), 5.0, 98.0)
  verdict, verdict_jp, advice = verdict_for_score(score)
  { date: ds, dow: dw, ending: ed, score: score, verdict: verdict, verdict_jp: verdict_jp, advice: advice, reasons: reasons }
end

by_machine_payload = {}
dow_by_key = dow_buckets.each_with_object({}) { |b, h| h[b[:dow]] = b }
ed_by_key = ending_buckets.each_with_object({}) { |b, h| h[b[:ending]] = b }

focus_names.each do |mn|
  m_list = machine_series[mn] || []

  m_dow = DOW_JP.map do |dw|
    summarize_machine_bucket("#{dw}曜日", m_list.select { |r| r[:dow] == dw }, dow_by_key[dw]).merge(dow: dw)
  end

  m_ed = (0..9).map do |ed|
    summarize_machine_bucket("#{ed}のつく日", m_list.select { |r| r[:ending] == ed }, ed_by_key[ed]).merge(ending: ed)
  end

  m_spec = {
    "post_closed" => summarize_machine_bucket("店休明け", m_list.select { |r| r[:is_post_closed] }, special_buckets["post_closed"]),
    "rebound_after_loss" => summarize_machine_bucket("前日当該機種回収(-200枚以下)の翌日", m_list.select { |r| r[:is_rebound_day] }, special_buckets["rebound_after_loss"]),
    "zorome" => summarize_machine_bucket("ゾロ目日", m_list.select { |r| r[:is_zorome] }, special_buckets["zorome"])
  }

  m_x_sigs = X_SIGNAL_DEFS.map do |sd|
    summarize_machine_bucket(
      sd[:label],
      m_list.select { |r| r[:prev_x].any? { |p| p["content"].to_s.match?(sd[:regex]) } },
      combined_signals_by_key[sd[:key]]
    ).merge(key: sd[:key], source: "X")
  end
  m_x_sigs << summarize_machine_bucket("参考X投稿あり(全体)の翌日", m_list.select { |r| !r[:prev_x].empty? }, combined_signals_by_key["x_any_next"]).merge(key: "x_any_next", source: "X")
  m_x_sigs << summarize_machine_bucket("参考X投稿なしの翌日", m_list.select { |r| r[:prev_x].empty? }, combined_signals_by_key["x_no_post"]).merge(key: "x_no_post", source: "X")

  m_line_sigs = LINE_SIGNAL_DEFS.map do |ld|
    summarize_machine_bucket(
      ld[:label],
      m_list.select { |r| ld[:proc].call(r[:target_line]) },
      combined_signals_by_key[ld[:key]]
    ).merge(key: ld[:key], source: "LINE")
  end

  m_all_sigs = (m_x_sigs + m_line_sigs).sort_by { |s| -s[:strength_score] }
  m_sig_by_key = m_all_sigs.each_with_object({}) { |b, h| h[b[:key]] = b }

  m_today = judge_machine_date(TARGET_DATE, m_dow, m_ed, m_spec, m_list.last, prev_day_x_posts, has_prev_day_x_coverage, today_line_msgs, has_line_coverage, m_sig_by_key)
  m_7d = (0..6).map do |off|
    judge_machine_date(TARGET_DATE + off, m_dow, m_ed, m_spec, m_list.last, prev_day_x_posts, has_prev_day_x_coverage, today_line_msgs, has_line_coverage, m_sig_by_key)
  end

  m_conds = (m_dow + m_ed).select { |b| b[:days] >= 1 || b[:blended_with_hall] }
  first_m_date = m_list.first ? m_list.first[:date][5, 5].tr("-", "/").sub(/\A0/, "").gsub("/0", "/") : nil
  latest_units = m_list.last ? m_list.last[:units] : 0
  m_note = m_list.empty? ? "台番データ蓄積待ち" : "#{first_m_date}〜#{m_list.size}日実測（#{latest_units}台設置）"

  by_machine_payload[mn] = {
    machine_name: mn,
    short_name: MachineHelper.short_name(mn),
    category: MachineHelper.machine_category(mn),
    sample_days: m_list.size,
    unit_count: latest_units,
    note: m_note,
    today_judgement: m_today,
    forecast_7d: m_7d,
    best_conditions: m_conds.sort_by { |b| -b[:strength_score] }.first(5),
    worst_conditions: m_conds.sort_by { |b| b[:strength_score] }.first(5),
    dow_stats: m_dow,
    ending_stats: m_ed,
    special_stats: m_spec,
    signal_stats: m_all_sigs
  }
end

# Combined judgement & 7-day forecast
latest_m = all_metrics.last
today_judgement = judge_combined_date(TARGET_DATE, dow_buckets, ending_buckets, special_buckets, latest_m, prev_day_x_posts, has_prev_day_x_coverage, today_line_msgs, has_line_coverage, combined_signals_by_key)
forecast_7d = (0..6).map do |off|
  judge_combined_date(TARGET_DATE + off, dow_buckets, ending_buckets, special_buckets, latest_m, prev_day_x_posts, has_prev_day_x_coverage, today_line_msgs, has_line_coverage, combined_signals_by_key)
end

all_conds = (ending_buckets + dow_buckets).select { |b| b[:days_hall] >= 3 }
best_conditions = all_conds.sort_by { |b| -b[:strength_score] }.first(5)
worst_conditions = all_conds.sort_by { |b| b[:strength_score] }.first(5)

payload = {
  store_name: CONFIG["store_name"],
  era_start_date: ERA_START,
  era_label: CONFIG["era_label"],
  target_date: TARGET_DATE.strftime("%Y-%m-%d"),
  generated_at: Time.now.strftime("%Y-%m-%d %H:%M:%S"),
  coverage: {
    era_hall_days: daily.size,
    era_unit_days: all_metrics.count { |m| m[:has_unit_data] },
    era_x_posts: x_posts.size,
    era_manager_posts: manager_posts.size,
    era_urajima_posts: manager_posts.size,
    era_line_messages: line_msgs.size,
    era_line_target_days: line_by_target_date.size,
    oldest_date: daily.first ? daily.first["date"] : nil,
    latest_date: daily.last ? daily.last["date"] : nil
  },
  today_judgement: today_judgement,
  forecast_7d: forecast_7d,
  best_conditions: best_conditions,
  worst_conditions: worst_conditions,
  dow_stats_era: dow_buckets,
  ending_stats_era: ending_buckets,
  x_signal_stats_era: (x_signal_stats_era + line_signal_stats_era).sort_by { |b| -b[:strength_score] },
  special_stats_era: special_buckets,
  by_machine: by_machine_payload,
  latest_line_messages: line_msgs.first(30).map do |l|
    { sent_date: l["sent_date"], sent_time: l["sent_time"], target_date: l["target_date"], is_morning: l["is_morning"].to_i == 1, content: l["content"] }
  end,
  closed_days: CLOSED_DAYS_LIST,
  user_notes: USER_NOTES
}

File.write(File.join(DATA_DIR, "latest_day_expectation.json"), JSON.pretty_generate(payload))

summary_out = {
  store: CONFIG["store_name"],
  era: "#{ERA_START}〜 (#{daily.size} hall days, #{all_metrics.count { |m| m[:has_unit_data] }} unit days, X:#{x_posts.size} posts, closed:#{CLOSED_DAYS_LIST.size})",
  combined_today: "#{today_judgement[:date]}(#{today_judgement[:dow]}) => #{today_judgement[:verdict_jp]} (#{today_judgement[:score].nil? ? '-' : "#{today_judgement[:score]}点"})",
  focus_machine_count: focus_names.size,
  by_machine_today: by_machine_payload.transform_values { |v| "#{v[:today_judgement][:verdict_jp]} (#{v[:today_judgement][:score].nil? ? '-' : "#{v[:today_judgement][:score]}点"})" }
}
puts JSON.pretty_generate(summary_out)
