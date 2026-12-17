#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "date"
require "csv"
require "open3"
require "fileutils"
require_relative "machine_helper"

ROOT = File.expand_path("..", __dir__)
DATA_DIR = File.join(ROOT, "data")
DB_PATH = File.join(DATA_DIR, "history.sqlite3")
USER_NOTES_PATH = File.join(DATA_DIR, "user_notes.txt")
CONFIG = JSON.parse(File.read(File.join(ROOT, "config.json"), encoding: "UTF-8"))
RULES = JSON.parse(File.read(File.join(DATA_DIR, "custom_rules.json"), encoding: "UTF-8"))

TARGET_DATE = ARGV[0] ? Date.parse(ARGV[0]) : Date.today
DOW_JP = %w[日 月 火 水 木 金 土].freeze

def load_user_notes(path)
  return [] unless File.exist?(path)
  notes = []
  File.read(path, encoding: "UTF-8").encode("UTF-8", invalid: :replace, undef: :replace, replace: "").each_line do |raw_line|
    line = raw_line.strip
    next if line.empty? || line.start_with?("#")
    if line =~ /\A\[(\d{4}-\d{2}-\d{2})\s+(\d{2}:\d{2})\]\s+\[([^\]]+)\]\s+(.+)\z/
      notes << { date: Regexp.last_match(1), time: Regexp.last_match(2), created_at: "#{Regexp.last_match(1)} #{Regexp.last_match(2)}", source: Regexp.last_match(3), text: Regexp.last_match(4).strip }
    else
      notes << { date: nil, time: nil, created_at: "", source: "note", text: line }
    end
  end
  notes.last(25).reverse
rescue StandardError
  []
end

USER_NOTES = load_user_notes(USER_NOTES_PATH)
RECENT_USER_NOTES = USER_NOTES.select do |n|
  next false if n[:date].nil?
  begin
    (TARGET_DATE - Date.parse(n[:date])).to_i.between?(0, 7)
  rescue ArgumentError
    false
  end
end

def query_json(sql)
  stdout, stderr, status = Open3.capture3("sqlite3", "-json", DB_PATH, sql)
  unless status.success?
    warn "SQLite query error: #{stderr}"
    exit 1
  end
  return [] if stdout.strip.empty?
  JSON.parse(stdout)
end

def query_json_safe(sql)
  query_json(sql)
rescue StandardError
  []
end

ERA_START = CONFIG["era_start_date"] || "2026-09-01"
OLD_EVENT_ENDINGS = Array(CONFIG["old_event_endings"]).map(&:to_i)
OLD_EVENT_LABEL = OLD_EVENT_ENDINGS.empty? ? "特定日" : "#{OLD_EVENT_ENDINGS.join('/')}のつく日"

daily = query_json("SELECT * FROM daily_results WHERE date >= '#{ERA_START}' ORDER BY date DESC;")
picks = query_json("SELECT * FROM daily_picks WHERE date >= '#{ERA_START}' ORDER BY date DESC;")
x_posts = query_json("SELECT * FROM x_posts WHERE posted_at >= '#{ERA_START}' ORDER BY posted_at DESC, fetched_at DESC LIMIT 60;")
unit_rows = begin
  query_json("SELECT date, machine_name FROM unit_daily_results WHERE date >= '#{ERA_START}';")
rescue SystemExit
  []
end

if daily.empty?
  warn "No data in history.sqlite3. Run fetch_minrepo.rb first."
  exit 1
end

daily_by_date = {}
daily.each { |d| daily_by_date[d["date"]] = d }

target_str = TARGET_DATE.strftime("%Y-%m-%d")
target_dow = DOW_JP[TARGET_DATE.wday]
target_day_ending = TARGET_DATE.day % 10
target_is_zorome = (TARGET_DATE.day >= 11 && TARGET_DATE.day % 11 == 0) || (TARGET_DATE.month == TARGET_DATE.day)
target_is_old_event = OLD_EVENT_ENDINGS.include?(target_day_ending)
special_note = (CONFIG["special_ending_notes"] || {})[target_day_ending.to_s]

picks_by_date = Hash.new { |h, k| h[k] = [] }
picks.each { |p| picks_by_date[p["date"]] << p }

# 1. Day-of-month ending stats (0..9)
ending_stats = (0..9).map do |digit|
  subset = daily.select { |d| Date.parse(d["date"]).day % 10 == digit }
  pos = subset.select { |d| !d["total_diff"].nil? && d["total_diff"] > 0 }
  avg_g = subset.map { |d| d["avg_games"] }.compact
  avg_d = pos.map { |d| d["avg_diff"] }.compact
  pick_days = subset.count { |d| !picks_by_date[d["date"]].empty? }
  {
    ending: digit,
    label: "#{digit}のつく日",
    days: subset.size,
    positive_days: pos.size,
    positive_rate: subset.empty? ? 0.0 : (pos.size.to_f / subset.size * 100).round(1),
    avg_games: avg_g.empty? ? 0 : (avg_g.sum.to_f / avg_g.size).round(0),
    avg_diff_when_pos: avg_d.empty? ? 0 : (avg_d.sum.to_f / avg_d.size).round(0),
    pick_day_rate: subset.empty? ? 0.0 : (pick_days.to_f / subset.size * 100).round(1),
    is_old_event: OLD_EVENT_ENDINGS.include?(digit)
  }
end

# 2. Day-of-week stats
dow_stats = DOW_JP.map do |dw|
  subset = daily.select { |d| d["dow"] == dw }
  pos = subset.select { |d| !d["total_diff"].nil? && d["total_diff"] > 0 }
  avg_g = subset.map { |d| d["avg_games"] }.compact
  {
    dow: dw,
    days: subset.size,
    positive_days: pos.size,
    positive_rate: subset.empty? ? 0.0 : (pos.size.to_f / subset.size * 100).round(1),
    avg_games: avg_g.empty? ? 0 : (avg_g.sum.to_f / avg_g.size).round(0)
  }
end

target_ending_stat = ending_stats.find { |s| s[:ending] == target_day_ending }
target_dow_stat = dow_stats.find { |s| s[:dow] == target_dow }

# Overall Day Grade
day_score = 40.0
day_reasons = []
if target_is_old_event
  day_score += 22.0
  day_reasons << (special_note || "旧イベント日（#{target_day_ending}のつく日）")
elsif special_note
  day_score += 8.0
  day_reasons << special_note
end
if target_is_zorome
  day_score += 14.0
  day_reasons << "旧イベント・ゾロ目日（#{TARGET_DATE.month}/#{TARGET_DATE.day}）"
end
if CONFIG["anniversary_date"] && TARGET_DATE.strftime("%m-%d") == CONFIG["anniversary_date"]
  day_score += 18.0
  day_reasons << "🎂 周年日（#{TARGET_DATE.month}/#{TARGET_DATE.day}）"
end
if target_ending_stat[:positive_rate] >= 50.0
  day_score += 15.0
  day_reasons << "#{target_day_ending}のつく日のプラス差枚率が#{target_ending_stat[:positive_rate]}%と優秀"
elsif target_ending_stat[:positive_rate] >= 35.0
  day_score += 7.0
  day_reasons << "#{target_day_ending}のつく日のプラス差枚率は#{target_ending_stat[:positive_rate]}%"
else
  day_reasons << "#{target_day_ending}のつく日の過去プラス差枚率は#{target_ending_stat[:positive_rate]}%"
end
if target_ending_stat[:avg_games] >= 3000
  day_score += 10.0
  day_reasons << "平均稼働 #{target_ending_stat[:avg_games]}G と高稼働傾向"
elsif target_ending_stat[:avg_games] >= 2200
  day_score += 5.0
end
if target_dow_stat[:positive_rate] >= 40.0
  day_score += 8.0
  day_reasons << "#{target_dow}曜日はプラス差枚率#{target_dow_stat[:positive_rate]}%と好調"
end

recent_7 = daily.first(7)
recent_7_pos = recent_7.count { |d| !d["total_diff"].nil? && d["total_diff"] > 0 }
if recent_7_pos >= 4
  day_score += 5.0
  day_reasons << "直近7日中#{recent_7_pos}日がプラス差枚で店舗状況良好"
end

if !RECENT_USER_NOTES.empty?
  latest_note = RECENT_USER_NOTES.first
  day_reasons << "📝 考察メモ反映(#{latest_note[:date][5, 5].tr('-', '/')}): #{latest_note[:text][0, 48]}"
end

day_score = [[day_score.round(1), 100.0].min, 10.0].max
day_grade = case day_score
            when 78..100 then "S"
            when 62...78 then "A"
            when 48...62 then "B"
            else "C"
            end

# 3. Parse recent X hints (@bugten_maruhan & @nasp_kyk)
recent_x = x_posts.first(12)
x_machine_hints = Hash.new { |h, k| h[k] = [] }
x_matsu_hints = Hash.new { |h, k| h[k] = [] }
manager_posts = []

recent_x.each do |xp|
  hints = begin JSON.parse(xp["extracted_hints"].to_s) rescue {} end
  is_mgr = xp["is_urajima"].to_i == 1
  manager_posts << xp if is_mgr
  boost = is_mgr ? 20.0 : 14.0

  (hints["machines"] || []).each do |mh|
    x_machine_hints[mh["target"]] << {
      boost: boost,
      is_manager: is_mgr,
      author_name: xp["author_name"],
      words: mh["matched_words"],
      posted_at: xp["posted_at"],
      snippet: xp["content"][0, 70]
    }
  end
  (hints["matsu"] || []).each do |md|
    x_matsu_hints[md.to_i] << {
      boost: boost,
      is_manager: is_mgr,
      author_name: xp["author_name"],
      posted_at: xp["posted_at"],
      snippet: xp["content"][0, 70]
    }
  end
end

# 4. Helper to score a machine given its pick rows
latest_data_date = Date.parse(daily.first["date"])
cutoff_30 = latest_data_date - 30
cutoff_90 = latest_data_date - 90

machine_picks = picks.select { |p| p["is_matsu"].to_i == 0 }
by_machine = Hash.new { |h, k| h[k] = [] }
machine_picks.each do |p|
  norm = MachineHelper.normalize_machine_name(p["machine_name"])
  by_machine[norm] << p
end

def score_machine(name:, display_name:, category:, rows:, x_targets:, x_machine_hints:, target_date:, target_day_ending:, target_dow:, target_is_old_event:, cutoff_30:, cutoff_90:, daily_by_date:, old_event_endings:, old_event_label:)
  dates = rows.map { |r| Date.parse(r["date"]) }.sort.reverse
  last_hit = dates.first

  rows_30 = rows.select { |r| Date.parse(r["date"]) >= cutoff_30 }
  rows_90 = rows.select { |r| Date.parse(r["date"]) >= cutoff_90 }

  w_30 = rows_30.sum { |r| r["tier_weight"].to_i }
  w_90 = rows_90.sum { |r| r["tier_weight"].to_i }
  w_all = rows.sum { |r| r["tier_weight"].to_i }

  star_all = rows.count { |r| r["tier"] == "☆" || r["tier"] == "◎" }
  circle_all = rows.count { |r| r["tier"] == "◯" }
  tri_all = rows.count { |r| r["tier"] == "▲" }

  star_30 = rows_30.count { |r| r["tier"] == "☆" || r["tier"] == "◎" }
  circle_30 = rows_30.count { |r| r["tier"] == "◯" }
  tri_30 = rows_30.count { |r| r["tier"] == "▲" }

  same_ending_rows = rows.select { |r| Date.parse(r["date"]).day % 10 == target_day_ending }
  same_ending_w = same_ending_rows.sum { |r| r["tier_weight"].to_i }

  event_rows = rows.select { |r| old_event_endings.include?(Date.parse(r["date"]).day % 10) }
  event_w = event_rows.sum { |r| r["tier_weight"].to_i }

  same_dow_rows = rows.select { |r| DOW_JP[Date.parse(r["date"]).wday] == target_dow }
  same_dow_w = same_dow_rows.sum { |r| r["tier_weight"].to_i }

  days_since = last_hit ? (target_date - last_hit).to_i : nil
  avg_interval = if dates.size >= 2
                   gaps = dates.each_cons(2).map { |a, b| (a - b).to_i }
                   (gaps.sum.to_f / gaps.size).round(1)
                 else
                   nil
                 end

  recent_score = [w_30 * 6.5 + w_90 * 2.5 + w_all * 1.2, 34.0].min
  ending_score = [same_ending_w * 8.0 + (target_is_old_event ? event_w * 2.5 : 0.0), 24.0].min
  dow_score = [same_dow_w * 4.5, 14.0].min

  cycle_score = 0.0
  cycle_note = nil
  if days_since.nil?
    cycle_score = 4.0
    cycle_note = "みんレポ選出待ち（台番データ蓄積中）"
  elsif days_since == 1
    cycle_score = 2.0
    cycle_note = "前日ピックアップ済（据え置き or 様子見）"
  elsif avg_interval && days_since >= (avg_interval * 0.65) && days_since <= (avg_interval * 1.8)
    cycle_score = 12.0
    cycle_note = "平均投入周期(約#{avg_interval}日)に合致（前回から#{days_since}日経過）"
  elsif days_since.between?(7, 35)
    cycle_score = 10.0
    cycle_note = "前回選出(#{last_hit.strftime('%m/%d')})から#{days_since}日経過でローテ頃合い"
  elsif days_since > 35
    cycle_score = 8.0
    cycle_note = "前回選出から#{days_since}日ぶり（そろそろ狙い目）"
  else
    cycle_score = 5.0
    cycle_note = "前回選出から#{days_since}日経過"
  end

  x_bonus = 0.0
  matched_x = []
  x_targets.each do |tk|
    (x_machine_hints[tk] || []).each do |e|
      x_bonus += e[:boost]
      matched_x << e
    end
  end
  x_bonus = [x_bonus, 28.0].min

  total_score = [[(recent_score + ending_score + dow_score + cycle_score + x_bonus).round(1), 99.0].min, 10.0].max
  rank_tier = case total_score
              when 70..100 then "S"
              when 54...70 then "A"
              when 38...54 then "B"
              else "C"
              end

  reasons = []
  if !matched_x.empty?
    u_tag = matched_x.any? { |m| m[:is_manager] } ? "【店長X示唆】" : "【考察X示唆】"
    words = matched_x.flat_map { |m| m[:words] }.uniq.first(4).join("・")
    reasons << "#{u_tag}キーワード一致（#{words}）"
  end
  if !same_ending_rows.empty?
    sample_dates = same_ending_rows.first(3).map { |r| "#{r["date"][5..9].tr("-", "/")}(#{r["tier"]})" }.join(", ")
    reasons << "#{target_day_ending}のつく日実績 #{same_ending_rows.size}回（#{sample_dates}）"
  end
  if !event_rows.empty?
    reasons << "旧イベ(#{old_event_label})実績 #{event_rows.size}回"
  end
  if !rows_30.empty?
    reasons << "直近30日で#{rows_30.size}回選出（☆◎#{star_30}/◯#{circle_30}/▲#{tri_30}）"
  elsif !rows_90.empty?
    reasons << "直近90日で#{rows_90.size}回選出（通算☆◎#{star_all}/◯#{circle_all}/▲#{tri_all}）"
  elsif !rows.empty?
    reasons << "通算#{rows.size}回選出（☆◎#{star_all}/◯#{circle_all}/▲#{tri_all}）"
  end
  if !same_dow_rows.empty?
    reasons << "#{target_dow}曜日の選出実績 #{same_dow_rows.size}回"
  end
  reasons << cycle_note if cycle_note

  hit_history = rows.map do |r|
    d = daily_by_date[r["date"]] || {}
    {
      date: r["date"],
      dow: d["dow"] || DOW_JP[Date.parse(r["date"]).wday],
      tier: r["tier"],
      total_diff: d["total_diff"],
      avg_games: d["avg_games"],
      report_url: d["report_url"]
    }
  end

  {
    machine_name: display_name,
    category: category,
    score: total_score,
    rank: rank_tier,
    components: {
      recent: recent_score.round(1),
      ending: ending_score.round(1),
      dow: dow_score.round(1),
      cycle: cycle_score.round(1),
      x_hint: x_bonus.round(1)
    },
    stats: {
      total_hits: rows.size,
      hits_30d: rows_30.size,
      hits_90d: rows_90.size,
      star: star_all,
      circle: circle_all,
      triangle: tri_all,
      same_ending_hits: same_ending_rows.size,
      event_hits: event_rows.size,
      same_dow_hits: same_dow_rows.size,
      last_hit_date: last_hit ? last_hit.strftime("%Y-%m-%d") : "-",
      days_since_last: days_since,
      avg_interval_days: avg_interval
    },
    recent_dates: hit_history.first(8),
    x_matched: !matched_x.empty?,
    reasons: reasons
  }
end

# 4A. Dynamically discover ALL FOCUS MACHINES (ハナハナ / ジャグラー partial match)
focus_names = MachineHelper.discover_focus_machines(unit_rows, picks, CONFIG)
focus_set = focus_names.each_with_object({}) { |n, h| h[n] = true }

machine_meta = {}
focus_names.each do |mn|
  m_key, m_spec = MachineHelper.resolve_koyaku_model(mn, RULES)
  machine_meta[mn] = {
    short_name: MachineHelper.short_name(mn),
    category: MachineHelper.machine_category(mn),
    koyaku_model_key: m_key,
    koyaku_model_label: m_spec ? m_spec["display_label"] : nil,
    koyaku_label: m_spec ? m_spec["label"] : "推計小役",
    koyaku_payout: m_spec ? m_spec["payout"] : nil,
    koyaku_good_th: m_spec ? m_spec["hidden_v_max_denom"] : nil,
    rb_good_th: m_spec ? m_spec["rb_s5"] : nil,
    is_fallback: m_spec ? (m_spec["is_fallback"] == true) : true
  }
end

focus_predictions = focus_names.map do |mn|
  rows = (by_machine[mn] || []).uniq { |r| [r["date"], r["tier"]] }.sort_by { |r| r["date"] }.reverse
  score_machine(
    name: mn,
    display_name: mn,
    category: MachineHelper.machine_category(mn),
    rows: rows,
    x_targets: MachineHelper.x_targets_for(mn),
    x_machine_hints: x_machine_hints,
    target_date: TARGET_DATE,
    target_day_ending: target_day_ending,
    target_dow: target_dow,
    target_is_old_event: target_is_old_event,
    cutoff_30: cutoff_30,
    cutoff_90: cutoff_90,
    daily_by_date: daily_by_date,
    old_event_endings: OLD_EVENT_ENDINGS,
    old_event_label: OLD_EVENT_LABEL
  )
end
focus_predictions.sort_by! { |m| [-m[:score], -m[:stats][:hits_30d], -m[:stats][:total_hits]] }

# 4B. Also keep all active machines for archive tab
retired_set = Array(CONFIG["retired_machines"]).each_with_object({}) { |n, h| h[MachineHelper.normalize_machine_name(n)] = true }
all_active_scores = []
by_machine.each do |name, rows|
  next if rows.empty?
  next if retired_set[name]
  last_hit = rows.map { |r| Date.parse(r["date"]) }.max
  next if last_hit < (latest_data_date - 120)
  matched_targets = x_machine_hints.keys.select { |k| name.include?(k) }
  all_active_scores << score_machine(
    name: name,
    display_name: name,
    category: MachineHelper.machine_category(name),
    rows: rows,
    x_targets: matched_targets,
    x_machine_hints: x_machine_hints,
    target_date: TARGET_DATE,
    target_day_ending: target_day_ending,
    target_dow: target_dow,
    target_is_old_event: target_is_old_event,
    cutoff_30: cutoff_30,
    cutoff_90: cutoff_90,
    daily_by_date: daily_by_date,
    old_event_endings: OLD_EVENT_ENDINGS,
    old_event_label: OLD_EVENT_LABEL
  )
end
all_active_scores.sort_by! { |m| [-m[:score], -m[:stats][:hits_30d], -m[:stats][:total_hits]] }

# 5. 末尾 (Last-digit) analysis
matsu_picks = picks.select { |p| p["is_matsu"].to_i == 1 }
matsu_stats = (0..9).map do |d|
  hits = matsu_picks.select { |p| p["matsu_digit"].to_i == d }
  same_ending_hits = hits.select { |p| Date.parse(p["date"]).day % 10 == target_day_ending }
  x_m = x_matsu_hints[d]
  score = hits.sum { |p| p["tier_weight"].to_i } * 6.0 + same_ending_hits.size * 12.0
  score += 10.0 if d == target_day_ending
  score += x_m.sum { |e| e[:boost] } unless x_m.empty?

  m_reasons = []
  m_reasons << "日付末尾(#{target_day_ending})と一致" if d == target_day_ending
  m_reasons << "過去実績 #{hits.size}回（直近: #{hits.first["date"]} #{hits.first["tier"]}）" unless hits.empty?
  m_reasons << "#{target_day_ending}のつく日に実績あり" unless same_ending_hits.empty?
  m_reasons << "X投稿に末尾#{d}示唆あり" unless x_m.empty?

  {
    digit: d,
    label: "末尾#{d}",
    score: [score.round(1), 99.0].min,
    total_hits: hits.size,
    same_ending_hits: same_ending_hits.size,
    last_hit_date: hits.first ? hits.first["date"] : nil,
    reasons: m_reasons.empty? ? ["過去実績少なめ"] : m_reasons
  }
end
matsu_ranked = matsu_stats.sort_by { |m| [-m[:score], -m[:total_hits], m[:digit]] }

# 6. Assemble output payload
result = {
  store_name: CONFIG["store_name"],
  store_short_name: CONFIG["store_short_name"] || CONFIG["store_name"],
  era_start_date: ERA_START,
  era_label: CONFIG["era_label"],
  x_account: CONFIG["x_account"],
  x_accounts: CONFIG["x_accounts"] || [],
  manager_keyword: CONFIG["manager_keyword"],
  focus_machine_patterns: MachineHelper.focus_patterns(CONFIG),
  generated_at: Time.now.strftime("%Y-%m-%d %H:%M:%S"),
  target_date: target_str,
  target_dow: target_dow,
  target_day_ending: target_day_ending,
  target_is_old_event: target_is_old_event,
  target_is_zorome: target_is_zorome,
  focus_machine_names: focus_names,
  machine_meta: machine_meta,
  data_coverage: {
    total_days: daily.size,
    oldest_date: daily.last["date"],
    latest_date: daily.first["date"],
    total_picks: picks.size
  },
  day_assessment: {
    grade: day_grade,
    score: day_score,
    reasons: day_reasons,
    ending_stat: target_ending_stat,
    dow_stat: target_dow_stat
  },
  x_summary: {
    total_tracked_posts: x_posts.size,
    manager_posts_count: manager_posts.size,
    urajima_posts_count: manager_posts.size,
    latest_posts: recent_x.first(10).map do |xp|
      {
        posted_at: xp["posted_at"],
        author_name: xp["author_name"],
        is_manager: xp["is_urajima"].to_i == 1,
        is_urajima: xp["is_urajima"].to_i == 1,
        content: xp["content"],
        post_url: xp["post_url"],
        hints: begin JSON.parse(xp["extracted_hints"].to_s) rescue {} end
      }
    end
  },
  top_machines: focus_predictions,
  all_active_machines: all_active_scores,
  matsu_ranking: matsu_ranked,
  matsu_by_digit: matsu_stats,
  ending_stats: ending_stats,
  dow_stats: dow_stats,
  user_notes: USER_NOTES,
  recent_daily: daily.first(60).map do |d|
    day_picks = picks_by_date[d["date"]] || []
    has_focus = day_picks.any? { |p| focus_set[MachineHelper.normalize_machine_name(p["machine_name"])] || MachineHelper.focus_machine?(p["machine_name"], CONFIG) }
    {
      date: d["date"],
      dow: d["dow"],
      total_diff: d["total_diff"],
      avg_diff: d["avg_diff"],
      avg_games: d["avg_games"],
      raw_picks: d["raw_picks"],
      report_url: d["report_url"],
      has_focus_hit: has_focus
    }
  end
}

File.write(File.join(DATA_DIR, "latest_analysis.json"), JSON.pretty_generate(result))

CSV.open(File.join(DATA_DIR, "export_predictions.csv"), "w", encoding: "UTF-8") do |csv|
  csv << %w[順位 ランク 機種名 カテゴリ 総合スコア 通算選出 直近30日選出 同末尾日実績 同曜日実績 X示唆 最終選出日 狙い根拠]
  result[:top_machines].each_with_index do |m, i|
    csv << [
      i + 1,
      m[:rank],
      m[:machine_name],
      m[:category],
      m[:score],
      m[:stats][:total_hits],
      m[:stats][:hits_30d],
      m[:stats][:same_ending_hits],
      m[:stats][:same_dow_hits],
      m[:x_matched] ? "あり" : "-",
      m[:stats][:last_hit_date],
      m[:reasons].join(" / ")
    ]
  end
end

puts JSON.pretty_generate({
  store: CONFIG["store_name"],
  target_date: "#{target_str}(#{target_dow})",
  day_grade: day_grade,
  day_score: day_score,
  focus_count: focus_names.size,
  focus_top_5: result[:top_machines].first(5).map { |m| "#{m[:rank]}(#{m[:score]}) #{m[:machine_name]}" },
  top_3_matsu: matsu_ranked.first(3).map { |m| "#{m[:label]}(#{m[:score]})" }
})
