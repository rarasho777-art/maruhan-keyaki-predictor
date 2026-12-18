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
CONFIG = JSON.parse(File.read(File.join(ROOT, "config.json"), encoding: "UTF-8"))
RULES = JSON.parse(File.read(File.join(DATA_DIR, "custom_rules.json"), encoding: "UTF-8"))

WEB_MONTHS_DIR = File.join(ROOT, "web", "data", "months")
ERA_START = CONFIG["era_start_date"] || "2025-12-01"
ERA_SHORT = ERA_START.slice(5, 5).tr("-", "/").sub(/\A0/, "").gsub("/0", "/")
TARGET_DATE = ARGV[0] ? Date.parse(ARGV[0]) : Date.today
DOW_JP = %w[日 月 火 水 木 金 土].freeze

FEATURE_KEYS = %w[
  rb_quality
  koyaku_hidden
  dip_raise
  stay
  neighbor_sync
  island_rotation
  empirical_pos
  unit_habit
  matsu_zorome
  trap_avoid
].freeze

FEATURE_LABELS = {
  "rb_quality" => "REG確率重視（直近REG強さ・真の高設定裏付け）",
  "koyaku_hidden" => "小役/REG優秀・差枚不発リベンジ",
  "dip_raise" => "3日以上連続凹み上げ（中〜高稼働・上限22%）",
  "stay" => "前日REG/小役裏付け好調の据え置き",
  "neighbor_sync" => "並び・隣スライド・対面/背中連動",
  "island_rotation" => "島ローテーション（5日以上高設定未投入）",
  "empirical_pos" => "実測ポジション傾向（角/角2/列）",
  "unit_habit" => "#{ERA_SHORT}〜台番別実測クセ（差枚＋REG高設定）",
  "matsu_zorome" => "#{ERA_SHORT}〜末尾・ゾロ目実測＋特定日",
  "trap_avoid" => "罠台（BIG先行REG悪・3連爆・低稼働）回避"
}.freeze

def sql_escape(val)
  return "NULL" if val.nil?
  return val.to_s if val.is_a?(Integer) || val.is_a?(Float)
  "'#{val.to_s.gsub("'", "''")}'"
end

def run_sql(sql)
  stdout, stderr, status = Open3.capture3("sqlite3", DB_PATH, stdin_data: sql)
  unless status.success?
    warn "SQLite error: #{stderr}"
    exit 1
  end
  stdout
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

def clamp(x, lo, hi)
  [[x, hi].min, lo].max
end

def rb_thresholds(machine)
  MachineHelper.rb_thresholds(machine, RULES)
end

def koyaku_model_for(machine)
  MachineHelper.resolve_koyaku_model(machine, RULES)
end

def calc_denom(games, count, fallback = nil)
  return fallback.to_f.round(1) if fallback && fallback.to_f > 0
  return nil if games.to_i <= 0 || count.to_i <= 0
  (games.to_f / count.to_i).round(1)
end

def fmt_prob(denom, digits = 1)
  return "-" if denom.nil? || denom.to_f <= 0
  "1/#{format("%.#{digits}f", denom.to_f)}"
end

def row_prob_bundle(r)
  return nil unless r
  g = r["games"].to_i
  bb = r["bb"].to_i
  rb = r["rb"].to_i
  bb_d = calc_denom(g, bb, r["bb_denom"])
  rb_d = calc_denom(g, rb, r["rb_denom"])
  gas_d = calc_denom(g, bb + rb, r["gassan_denom"])
  gas_s = (r["gassan_str"] && !r["gassan_str"].to_s.strip.empty? && r["gassan_str"] != "-") ? r["gassan_str"] : fmt_prob(gas_d, 1)
  {
    date: r["date"],
    diff: r["diff_medals"].to_i,
    games: g,
    payout_rate: r["payout_rate"] ? r["payout_rate"].to_f.round(1) : nil,
    bb: bb,
    rb: rb,
    bb_denom: bb_d,
    rb_denom: rb_d,
    bb_prob: fmt_prob(bb_d, 1),
    rb_prob: fmt_prob(rb_d, 1),
    gassan: gas_s,
    gassan_denom: gas_d,
    est_koyaku: r["est_koyaku_denom"] ? r["est_koyaku_denom"].to_f.round(2) : nil,
    is_win: r["is_win"].to_i == 1,
    is_high: r["is_high_est"].to_i == 1,
    is_hidden_v: r["is_hidden_v"].to_i == 1,
    is_trap: r["is_trap_fake"].to_i == 1
  }
end

run_sql(<<~SQL)
  CREATE TABLE IF NOT EXISTS unit_predictions_v2 (
    target_date TEXT NOT NULL,
    machine_name TEXT NOT NULL,
    unit_no INTEGER NOT NULL,
    rank_in_machine INTEGER NOT NULL,
    total_score REAL NOT NULL,
    features_json TEXT,
    warnings_json TEXT,
    reasons TEXT,
    predicted_at TEXT,
    PRIMARY KEY (target_date, machine_name, unit_no)
  );
  CREATE TABLE IF NOT EXISTS prediction_evaluations (
    target_date TEXT NOT NULL,
    machine_name TEXT NOT NULL,
    top3_units TEXT,
    top3_avg_diff REAL,
    machine_avg_diff REAL,
    edge_medals REAL,
    top3_win_count INTEGER,
    top3_high_count INTEGER,
    top5_avg_diff REAL,
    top5_high_count INTEGER,
    evaluated_at TEXT,
    PRIMARY KEY (target_date, machine_name)
  );
  CREATE TABLE IF NOT EXISTS model_weights_v2 (
    machine_name TEXT PRIMARY KEY,
    weights_json TEXT,
    eval_days INTEGER,
    avg_edge_medals REAL,
    top3_win_rate REAL,
    top3_high_rate REAL,
    learned_insight TEXT,
    updated_at TEXT
  );
SQL

all_unit_rows = begin
  query_json("SELECT * FROM unit_daily_results WHERE date >= '#{ERA_START}' ORDER BY date ASC, unit_no ASC;")
rescue SystemExit
  []
end
all_picks = query_json("SELECT * FROM daily_picks WHERE date >= '#{ERA_START}';")
hall_matsu_rows = all_picks.select { |r| r["is_matsu"].to_i == 1 }

hall_matsu_score_by_digit = Hash.new(0.0)
hall_matsu_rows.each { |r| hall_matsu_score_by_digit[r["matsu_digit"].to_i] += r["tier_weight"].to_f }
max_hm = [hall_matsu_score_by_digit.values.max.to_f, 1.0].max

def physical_neighbors(machine, u, units_sorted)
  layout = RULES.dig("island_layouts", machine)
  same_row = []
  facing = []
  back = []

  if layout && layout["rows"]
    layout["rows"].each do |row|
      idx = row.index(u)
      next unless idx
      same_row << row[idx - 1] if idx > 0
      same_row << row[idx + 1] if idx < row.size - 1
    end
    (layout["facing_pairs"] || []).each do |a, b|
      facing << b if a == u
      facing << a if b == u
    end
    (layout["back_to_back_pairs"] || []).each do |a, b|
      back << b if a == u
      back << a if b == u
    end
  else
    idx = units_sorted.index(u)
    if idx
      same_row << units_sorted[idx - 1] if idx > 0
      same_row << units_sorted[idx + 1] if idx < units_sorted.size - 1
    end
  end

  { same_row: same_row, facing: facing, back: back }
end

def compute_features_empirical(machine, rows_before, eval_date_str, units_sorted, hall_matsu_score_by_digit, max_hm)
  return [{}, {}] if rows_before.empty?

  eval_date = Date.parse(eval_date_str)
  eval_ending = eval_date.day % 10
  eval_dow = DOW_JP[eval_date.wday]
  is_event_day = Array(CONFIG["old_event_endings"]).include?(eval_ending)
  is_zorome_day = (eval_date.month == eval_date.day) || (eval_date.day >= 11 && eval_date.day % 11 == 0)

  _, k_cfg = koyaku_model_for(machine)
  rb_th = rb_thresholds(machine)
  layout = RULES.dig("island_layouts", machine) || {}
  corners = layout["corners"] || [units_sorted.first, units_sorted.last].compact
  corner2 = layout["corner2_units"] || (units_sorted.size >= 4 ? [units_sorted[1], units_sorted[-2]] : [])

  dates_asc = rows_before.map { |r| r["date"] }.uniq.sort
  prev_date = dates_asc.last
  prev2_date = dates_asc.size >= 2 ? dates_asc[-2] : nil
  prev3_date = dates_asc.size >= 3 ? dates_asc[-3] : nil

  by_unit = Hash.new { |h, k| h[k] = [] }
  by_date_unit = {}
  rows_before.each do |r|
    u = r["unit_no"].to_i
    by_unit[u] << r
    by_date_unit[[r["date"], u]] = r
  end

  prev_koyakus = rows_before.select { |r| r["date"] == prev_date && r["games"].to_i >= 2500 && r["est_koyaku_denom"] }.map { |r| r["est_koyaku_denom"].to_f }
  prev_island_avg_koyaku = prev_koyakus.empty? ? nil : (prev_koyakus.sum / prev_koyakus.size).round(2)

  pos_stats = {}
  {
    corner: rows_before.select { |r| corners.include?(r["unit_no"].to_i) },
    corner2: rows_before.select { |r| corner2.include?(r["unit_no"].to_i) },
    inner: rows_before.reject { |r| corners.include?(r["unit_no"].to_i) || corner2.include?(r["unit_no"].to_i) }
  }.each do |pos_k, sub|
    avg_d = sub.empty? ? 0.0 : sub.sum { |r| r["diff_medals"].to_f } / sub.size
    high_r = sub.empty? ? 0.14 : sub.count { |r| r["is_high_est"].to_i == 1 }.to_f / sub.size
    pos_stats[pos_k] = clamp(0.40 + avg_d / 1200.0 + (high_r - 0.14) * 1.4, 0.10, 0.95)
  end

  matsu_avg = {}
  (0..9).each do |d|
    sub = rows_before.select { |r| r["unit_no"].to_i % 10 == d }
    matsu_avg[d] = sub.empty? ? 0.0 : sub.sum { |r| r["diff_medals"].to_f } / sub.size
  end

  features_by_unit = {}
  meta_by_unit = {}

  units_sorted.each do |u|
    uhist = by_unit[u]
    prev_r = by_date_unit[[prev_date, u]]
    prev2_r = prev2_date ? by_date_unit[[prev2_date, u]] : nil
    prev3_r = prev3_date ? by_date_unit[[prev3_date, u]] : nil

    recent3 = [prev_r, prev2_r, prev3_r].compact
    cum3_diff = recent3.sum { |r| r["diff_medals"].to_i }

    consec_pos = 0
    recent3.each do |r|
      if r["diff_medals"].to_i >= 400 || r["is_high_est"].to_i == 1
        consec_pos += 1
      else
        break
      end
    end

    consec_neg = 0
    neg_streak_rows = []
    if prev_r && prev_r["diff_medals"].to_i < 0
      uhist.reverse_each do |r|
        if r["diff_medals"].to_i < 0
          consec_neg += 1
          neg_streak_rows << r
        else
          break
        end
      end
    end
    neg_streak_cum_diff = neg_streak_rows.sum { |r| r["diff_medals"].to_i }
    neg_recent_for_g = neg_streak_rows.first(3)
    neg_recent3_avg_games = neg_recent_for_g.empty? ? 0 : (neg_recent_for_g.sum { |r| r["games"].to_i }.to_f / neg_recent_for_g.size).round(0)
    neg_all_avg_games = neg_streak_rows.empty? ? 0 : (neg_streak_rows.sum { |r| r["games"].to_i }.to_f / neg_streak_rows.size).round(0)
    prev_games_for_neg = (consec_neg > 0 && prev_r) ? prev_r["games"].to_i : 0
    neg_streak_avg_games = consec_neg > 0 ? [neg_recent3_avg_games, neg_all_avg_games, (prev_games_for_neg >= 1800 ? prev_games_for_neg : 0)].max : 0
    had_hidden_v_streak = neg_streak_rows.first(2).any? { |r| r["is_hidden_v"].to_i == 1 }

    days_since_high = 0
    uhist.reverse_each do |r|
      break if r["is_high_est"].to_i == 1
      days_since_high += 1
    end

    warnings = []
    severe_warning = false
    tags = []

    prev_rb_d = prev_r ? calc_denom(prev_r["games"], prev_r["rb"], prev_r["rb_denom"]) : nil

    # 1. rb_quality
    f_rb = 0.25
    if prev_r && prev_r["games"].to_i >= 2500 && prev_rb_d
      if prev_rb_d <= rb_th[:s6]
        f_rb = 0.92
        tags << "前日REG設定6水準(1/#{prev_rb_d.round(0)})"
      elsif prev_rb_d <= rb_th[:s5]
        f_rb = 0.78
        tags << "前日REG設定5水準(1/#{prev_rb_d.round(0)})"
      elsif prev_rb_d <= rb_th[:s4]
        f_rb = 0.56
      elsif prev_rb_d >= rb_th[:bad]
        f_rb = 0.10
      else
        f_rb = 0.30
      end
    end
    r3_g = recent3.sum { |r| r["games"].to_i }
    r3_rb = recent3.sum { |r| r["rb"].to_i }
    if r3_g >= 6000 && r3_rb > 0
      r3_rb_d = r3_g.to_f / r3_rb
      if r3_rb_d <= rb_th[:s5]
        f_rb += 0.14
        tags << "3日累計REG良好(1/#{r3_rb_d.round(0)})" unless tags.any? { |t| t.include?("REG") }
      elsif r3_rb_d >= rb_th[:bad]
        f_rb -= 0.10
      end
    end
    f_rb = clamp(f_rb, 0.0, 1.0)

    # 2. koyaku_hidden
    f_hidden = 0.0
    if prev_r && prev_r["games"].to_i >= (k_cfg["min_games"] || 3000)
      kd = prev_r["est_koyaku_denom"]
      rel_diff = (kd && prev_island_avg_koyaku) ? (prev_island_avg_koyaku - kd.to_f) : 0.0
      if prev_r["is_hidden_v"].to_i == 1
        f_hidden += 0.68
        f_hidden += 0.16 if rel_diff >= 0.15
        k_part = kd ? "#{k_cfg['label']}1/#{kd}" : ""
        rb_part = prev_rb_d ? "REG1/#{prev_rb_d.round(0)}" : ""
        tags << "隠れ高設定不発(#{[rb_part, k_part].reject(&:empty?).join('・')})"
      elsif kd && rel_diff >= 0.20 && prev_r["diff_medals"].to_i <= 200
        f_hidden += 0.45
        tags << "相対#{k_cfg['label']}優秀不発(1/#{kd})"
      end
      if prev_rb_d && prev_rb_d <= rb_th[:s5] && prev_r["diff_medals"].to_i <= 300 && prev_r["games"].to_i >= 3500
        f_hidden += 0.35
        tags << "高稼働REG優秀不発(1/#{prev_rb_d.round(0)})" unless tags.any? { |t| t.include?("REG") }
      end
    end
    if prev_r && prev2_r && prev_r["is_hidden_v"].to_i == 1 && prev2_r["is_hidden_v"].to_i == 1
      f_hidden += 0.20
      tags << "2日連続隠れ高設定不発"
    end
    f_hidden = clamp(f_hidden, 0.0, 1.0)

    # 3. dip_raise
    f_dip = 0.0
    if consec_neg >= 3
      if neg_streak_avg_games >= 1500
        f_dip = 0.62
        f_dip += 0.12 if consec_neg == 3 || consec_neg >= 5
        f_dip += 0.12 if neg_streak_avg_games >= 2800 || had_hidden_v_streak
        f_dip += 0.12 if cum3_diff <= -3000 || neg_streak_cum_diff <= -4500
        tags << "#{consec_neg}日連続凹み上げ候補(累計#{neg_streak_cum_diff}枚/稼働#{neg_streak_avg_games}G)"
      elsif neg_streak_avg_games >= 1200
        ratio = (neg_streak_avg_games - 1200.0) / 300.0
        f_dip = 0.36 + 0.18 * ratio
        tags << "#{consec_neg}日連続凹み(累計#{neg_streak_cum_diff}枚/稼働#{neg_streak_avg_games}G)"
      else
        f_dip = 0.0
      end
    elsif consec_neg == 1 || consec_neg == 2
      f_dip = 0.08
    end
    f_dip = clamp(f_dip, 0.0, 1.0)

    # 4. stay
    f_stay = 0.0
    if prev_r && prev_r["is_trap_fake"].to_i == 0
      d1 = prev_r["diff_medals"].to_i
      g1 = prev_r["games"].to_i
      high1 = prev_r["is_high_est"].to_i == 1
      kd1 = prev_r["est_koyaku_denom"]
      if consec_pos >= (RULES["consecutive_hot_cooldown_days"] || 3)
        f_stay = 0.05
        warnings << "3日連続好調の4日目（下げ調整警戒）"
        severe_warning = true
      else
        f_stay += 0.50 if high1
        f_stay += 0.25 if prev_rb_d && prev_rb_d <= rb_th[:s5] && g1 >= 3000
        f_stay += 0.20 if kd1 && kd1.to_f <= k_cfg["hidden_v_max_denom"].to_f && g1 >= (k_cfg["min_games"] || 3000)
        f_stay += clamp(d1 / 4000.0, 0.0, 0.20) if d1 > 0 && g1 >= 2500
        f_stay += 0.12 if consec_pos == 2 && high1
      end
    elsif prev_r && prev_r["is_trap_fake"].to_i == 1
      rb_txt = prev_rb_d ? "REG1/#{prev_rb_d.round(0)}" : "REG弱"
      k_txt = prev_r["est_koyaku_denom"] ? "#{k_cfg['label']}1/#{prev_r['est_koyaku_denom']}" : ""
      warnings << "BIG先行・#{[rb_txt, k_txt].reject(&:empty?).join('/')}フェイク罠警戒"
      severe_warning = true
    end
    f_stay = clamp(f_stay, 0.0, 1.0)

    # 5. neighbor_sync
    nb = physical_neighbors(machine, u, units_sorted)
    f_neigh = 0.0
    hot_same = []
    hot_pair = []
    nb[:same_row].each do |nu|
      nr = by_date_unit[[prev_date, nu]]
      next unless nr
      if nr["is_high_est"].to_i == 1 || nr["is_hidden_v"].to_i == 1
        f_neigh += 0.52
        hot_same << nu
      elsif nr["diff_medals"].to_i >= 1000 && nr["is_trap_fake"].to_i == 0
        f_neigh += 0.22
        hot_same << nu
      end
    end
    (nb[:facing] + nb[:back]).uniq.each do |pu|
      pr = by_date_unit[[prev_date, pu]]
      next unless pr
      if pr["is_high_est"].to_i == 1 || pr["is_hidden_v"].to_i == 1
        f_neigh += 0.38
        hot_pair << pu
      end
    end
    tags << "隣(#{hot_same.join('・')}番)好調スライド/並び" unless hot_same.empty?
    tags << "対面/背中(#{hot_pair.join('・')}番)連動" unless hot_pair.empty?
    f_neigh = clamp(f_neigh, 0.0, 1.0)

    # 6. island_rotation
    recent5_avg_g = uhist.last(5).empty? ? 0 : (uhist.last(5).sum { |r| r["games"].to_i }.to_f / uhist.last(5).size).round(0)
    f_rot = if days_since_high >= 7 && recent5_avg_g >= 1800
              tags << "島ローテ候補(#{days_since_high}日間高設定未投入)"
              0.82
            elsif days_since_high >= 5 && recent5_avg_g >= 1500
              0.62
            elsif days_since_high >= 3
              0.38
            else
              0.15
            end

    # 7. empirical_pos
    f_pos = if corners.include?(u)
              pos_stats[:corner]
            elsif corner2.include?(u)
              pos_stats[:corner2]
            else
              pos_stats[:inner]
            end
    tags << "角台(実測スコア#{(pos_stats[:corner] * 100).round(0)})" if corners.include?(u) && pos_stats[:corner] >= 0.55

    # 8. unit_habit
    n = uhist.size
    if n > 0
      avg_d = uhist.sum { |r| r["diff_medals"].to_f } / n
      high_cnt = uhist.count { |r| r["is_high_est"].to_i == 1 }
      same_dow = uhist.select { |r| DOW_JP[Date.parse(r["date"]).wday] == eval_dow }
      dow_high_bonus = same_dow.count { |r| r["is_high_est"].to_i == 1 } >= 2 ? 0.16 : 0.0
      smooth_diff = (avg_d * n) / (n + 5.0)
      smooth_high = (high_cnt + 0.7) / (n + 5.0)
      f_habit = clamp(0.32 + (smooth_diff / 1500.0) + (smooth_high - 0.14) * 1.4 + dow_high_bonus, 0.0, 1.0)
    else
      f_habit = 0.32
    end

    # 9. matsu_zorome
    digit = u % 10
    is_zorome_unit = (u % 10 == (u / 10) % 10)
    m_avg_norm = clamp(0.35 + matsu_avg[digit] / 2000.0, 0.0, 0.72)
    hall_m_norm = (hall_matsu_score_by_digit[digit] / max_hm) * 0.18
    event_m_bonus = 0.0
    if is_event_day && digit == eval_ending
      event_m_bonus = 0.30
      tags << "特定日末尾#{digit}一致"
    elsif digit == eval_ending
      event_m_bonus = 0.14
    end
    if is_zorome_day && is_zorome_unit
      event_m_bonus += 0.30
      tags << "ゾロ目日×ゾロ目台番"
    end
    f_matsu = clamp(m_avg_norm + hall_m_norm + event_m_bonus, 0.0, 1.0)

    # 10. trap_avoid
    f_avoid = 0.90
    if prev_r
      d1 = prev_r["diff_medals"].to_i
      g1 = prev_r["games"].to_i
      if prev_r["is_trap_fake"].to_i == 1
        f_avoid -= 0.65
        severe_warning = true
      end
      if consec_pos >= (RULES["consecutive_hot_cooldown_days"] || 3)
        f_avoid -= 0.60
        severe_warning = true
      end
      if consec_neg >= 2 && neg_streak_avg_games < 1200
        f_avoid -= 0.55
        warnings << "低稼働(平均#{neg_streak_avg_games}G)#{consec_neg}連凹み放置罠"
        severe_warning = true
      elsif d1.between?(-600, -100) && g1 < (RULES["neglect_low_games_threshold"] || 1000)
        f_avoid -= 0.45
        warnings << "低稼働(#{g1}G)中途半端凹み放置（変更優先度低）"
        severe_warning = true
      end
    end
    f_avoid = clamp(f_avoid, 0.02, 1.0)

    features_by_unit[u] = {
      "rb_quality" => f_rb.round(4),
      "koyaku_hidden" => f_hidden.round(4),
      "dip_raise" => f_dip.round(4),
      "stay" => f_stay.round(4),
      "neighbor_sync" => f_neigh.round(4),
      "island_rotation" => f_rot.round(4),
      "empirical_pos" => f_pos.round(4),
      "unit_habit" => f_habit.round(4),
      "matsu_zorome" => f_matsu.round(4),
      "trap_avoid" => f_avoid.round(4)
    }
    meta_by_unit[u] = {
      warnings: warnings.uniq,
      severe_warning: severe_warning,
      tags: tags.uniq,
      cum3_diff: cum3_diff,
      consec_pos_days: consec_pos,
      consec_neg_days: consec_neg,
      neg_streak_cum_diff: neg_streak_cum_diff,
      neg_streak_avg_games: neg_streak_avg_games,
      days_since_high: days_since_high,
      prev_island_avg_koyaku: prev_island_avg_koyaku
    }
  end

  [features_by_unit, meta_by_unit]
end

def normalize_weights(raw_w)
  w = raw_w.transform_values(&:to_f)
  caps = Hash.new(0.24)
  caps["dip_raise"] = 0.22
  floor_v = 0.03

  6.times do
    sum = w.values.sum
    sum = 1.0 if sum <= 0
    w = w.transform_values { |v| v / sum }
    changed = false
    w.each do |k, v|
      if v > caps[k]
        w[k] = caps[k]
        changed = true
      elsif v < floor_v
        w[k] = floor_v
        changed = true
      end
    end
    break unless changed
  end

  sum = w.values.sum
  sum = 1.0 if sum <= 0
  w.transform_values { |v| (v / sum).round(4) }
end

def build_reasons_empirical(u, feats, meta, uhist, prev_r, machine)
  _, k_cfg = koyaku_model_for(machine)
  k_label = k_cfg ? k_cfg["label"] : "推計小役"
  reasons = []

  meta[:tags].each { |t| reasons << "★#{t}" }

  if prev_r
    d1 = prev_r["diff_medals"].to_i
    g1 = prev_r["games"].to_i
    kd = prev_r["est_koyaku_denom"]
    rb_d = calc_denom(g1, prev_r["rb"], prev_r["rb_denom"])
    rb_txt = rb_d ? "REG1/#{rb_d.round(0)}" : ""
    k_txt = kd ? "#{k_label}1/#{kd}" : ""
    detail = [rb_txt, k_txt].reject(&:empty?).join("/")
    if feats["stay"] >= 0.50
      reasons << "前日好調(#{d1 >= 0 ? "+#{d1}" : d1}枚/#{g1}G#{detail.empty? ? '' : "/#{detail}"})→据え置き有力"
    elsif feats["dip_raise"] >= 0.50 && !meta[:tags].any? { |t| t.include?("連続凹み") }
      reasons << "#{meta[:consec_neg_days]}日連続凹み(累計#{meta[:neg_streak_cum_diff]}枚/稼働#{meta[:neg_streak_avg_games]}G)→上げ候補"
    end
  end

  if uhist.size >= 3
    high_cnt = uhist.count { |r| r["is_high_est"].to_i == 1 }
    avg_d = (uhist.sum { |r| r["diff_medals"].to_f } / uhist.size).round(0)
    if high_cnt >= 2 || avg_d >= 300
      reasons << "#{ERA_SHORT}〜#{uhist.size}日平均#{avg_d >= 0 ? "+#{avg_d}" : avg_d}枚(REG裏付け高設定#{high_cnt}回)"
    end
  end

  meta[:warnings].each { |w| reasons << "⚠#{w}" }
  reasons.uniq.first(4)
end

def compute_streak_stats(m_rows)
  by_date = Hash.new { |h, k| h[k] = [] }
  m_rows.each { |r| by_date[r["date"]] << r }
  mach_avg_by_date = {}
  by_date.each do |d, rows|
    mach_avg_by_date[d] = rows.sum { |r| r["diff_medals"].to_f } / [rows.size, 1].max
  end

  by_unit = Hash.new { |h, k| h[k] = [] }
  m_rows.each { |r| by_unit[r["unit_no"].to_i] << r }

  buckets = {
    "prev_pos" => { label: "前日プラス(0日凹み)", rows: [], kind: "neutral" },
    "neg_1" => { label: "1日凹み", rows: [], kind: "warn" },
    "neg_2" => { label: "2日連続凹み", rows: [], kind: "warn" },
    "neg_3" => { label: "🔥 3日連続凹み", rows: [], kind: "hot" },
    "neg_4" => { label: "4日連続凹み", rows: [], kind: "hot" },
    "neg_5p" => { label: "🔥 5日以上連続凹み", rows: [], kind: "hot" },
    "cum3_m3000" => { label: "🔥 3日累計 -3,000枚以下", rows: [], kind: "hot" },
    "low_g_trap" => { label: "⚠ 連日凹み×低稼働(<1500G)", rows: [], kind: "trap" }
  }

  by_unit.each_value do |urows|
    urows.each_with_index do |r, idx|
      next if idx == 0
      prev_rows = urows[0...idx]
      cneg = 0
      neg_slice = []
      prev_rows.reverse_each do |pr|
        if pr["diff_medals"].to_i < 0
          cneg += 1
          neg_slice << pr
        else
          break
        end
      end
      edge = r["diff_medals"].to_f - mach_avg_by_date[r["date"]].to_f
      rec = { diff: r["diff_medals"].to_f, edge: edge, win: r["is_win"].to_i, high: r["is_high_est"].to_i }

      bkey = case cneg
             when 0 then "prev_pos"
             when 1 then "neg_1"
             when 2 then "neg_2"
             when 3 then "neg_3"
             when 4 then "neg_4"
             else "neg_5p"
             end
      buckets[bkey][:rows] << rec

      if idx >= 3
        cum3 = prev_rows.last(3).sum { |pr| pr["diff_medals"].to_i }
        buckets["cum3_m3000"][:rows] << rec if cum3 <= -3000
      end
      if cneg >= 2
        g_slice = neg_slice.first(3)
        avg_g = g_slice.sum { |pr| pr["games"].to_i }.to_f / g_slice.size
        buckets["low_g_trap"][:rows] << rec if avg_g < 1500
      end
    end
  end

  buckets.map do |k, b|
    rs = b[:rows]
    n = rs.size
    {
      key: k,
      label: b[:label],
      kind: b[:kind],
      samples: n,
      avg_diff: n > 0 ? (rs.sum { |x| x[:diff] } / n).round(1) : nil,
      edge_medals: n > 0 ? (rs.sum { |x| x[:edge] } / n).round(1) : nil,
      win_rate: n > 0 ? (rs.sum { |x| x[:win] }.to_f / n * 100).round(1) : nil,
      high_rate: n > 0 ? (rs.sum { |x| x[:high] }.to_f / n * 100).round(1) : nil
    }
  end
end

def compute_daily_rule_audit(machine, m_rows, final_w, top_picks, target_str, active_units)
  dates = m_rows.map { |r| r["date"] }.uniq.sort
  return nil if dates.size < 4

  by_date = Hash.new { |h, k| h[k] = [] }
  by_date_unit = {}
  m_rows.each do |r|
    by_date[r["date"]] << r
    by_date_unit[[r["date"], r["unit_no"].to_i]] = r
  end

  mach_avg_by_date = {}
  by_date.each do |d, rows|
    mach_avg_by_date[d] = rows.sum { |r| r["diff_medals"].to_f } / [rows.size, 1].max
  end

  layout = RULES.dig("island_layouts", machine) || {}
  corners = layout["corners"] || [active_units.first, active_units.last].compact
  corner2 = layout["corner2_units"] || (active_units.size >= 4 ? [active_units[1], active_units[-2]] : [])
  rb_th = rb_thresholds(machine)
  _, k_cfg = koyaku_model_for(machine)

  rule_defs = [
    ["rb_hidden_revenge", "REG優秀不発 → 翌日リベンジ", "REG確率"],
    ["koyaku_hidden_revenge", "#{k_cfg['label']}良好不発 → 翌日リベンジ", "小役"],
    ["rb_high_stay", "前日REG裏付け高設定 → 翌日据え置き", "据え置き"],
    ["neighbor_slide", "前日高設定の隣 → 翌日スライド/並び", "並び/隣"],
    ["facing_back_sync", "対面・背中合わせ連動投入", "島配置"],
    ["dip_3plus", "3日以上連続凹み(中〜高稼働) → 上げ", "凹み上げ"],
    ["island_rotation_5d", "島ローテ(5日以上高設定未投入台)", "ローテ"],
    ["corner_unit", "角台への投入", "位置"],
    ["corner2_unit", "角2(内角)への投入", "位置"],
    ["date_matsu_match", "日付末尾一致台への投入", "末尾"],
    ["habit_top5", "#{ERA_SHORT}〜台番実績上位(ベース高め/推し台)", "台クセ"],
    ["fake_trap_avoid", "⚠ BIG先行・REG/小役悪フェイク罠の翌日", "回避検証"]
  ]

  buckets = {}
  rule_defs.each { |k, lbl, cat| buckets[k] = { key: k, label: lbl, category: cat, all: [], r14: [], r7: [] } }

  cut14 = dates.size > 14 ? dates[-14] : dates.first
  cut7 = dates.size > 7 ? dates[-7] : dates.first

  running_hist = Hash.new { |h, k| h[k] = [] }
  dates.each_with_index do |d_str, d_idx|
    today_rows = by_date[d_str]
    if d_idx >= 2
      prev_d = dates[d_idx - 1]
      d_ending = Date.parse(d_str).day % 10
      units_today = today_rows.map { |r| r["unit_no"].to_i }.uniq.sort
      habit_ranked = units_today.map do |u|
        uh = running_hist[u]
        avg_d = uh.empty? ? 0.0 : uh.sum { |r| r["diff_medals"].to_f } / uh.size
        [u, avg_d]
      end.sort_by { |_, v| -v }.first([5, (units_today.size / 3.0).ceil].min).map(&:first)

      today_rows.each do |r|
        u = r["unit_no"].to_i
        uh = running_hist[u]
        prev_r = by_date_unit[[prev_d, u]]
        edge = r["diff_medals"].to_f - mach_avg_by_date[d_str].to_f
        rec = { edge: edge, diff: r["diff_medals"].to_f, high: r["is_high_est"].to_i, win: r["is_win"].to_i }
        nb = physical_neighbors(machine, u, units_today)

        add_rec = ->(rk) {
          buckets[rk][:all] << rec
          buckets[rk][:r14] << rec if d_str >= cut14
          buckets[rk][:r7] << rec if d_str >= cut7
        }

        if prev_r
          pr_rb = calc_denom(prev_r["games"], prev_r["rb"], prev_r["rb_denom"])
          pr_kd = prev_r["est_koyaku_denom"]
          add_rec.call("rb_hidden_revenge") if prev_r["games"].to_i >= 3000 && pr_rb && pr_rb <= rb_th[:s5] && prev_r["diff_medals"].to_i <= 300
          add_rec.call("koyaku_hidden_revenge") if prev_r["games"].to_i >= (k_cfg["min_games"] || 3000) && pr_kd && pr_kd.to_f <= k_cfg["hidden_v_max_denom"].to_f && prev_r["diff_medals"].to_i <= 250
          add_rec.call("rb_high_stay") if prev_r["is_high_est"].to_i == 1
          add_rec.call("fake_trap_avoid") if prev_r["is_trap_fake"].to_i == 1
        end

        if nb[:same_row].any? { |nu| (nr = by_date_unit[[prev_d, nu]]) && (nr["is_high_est"].to_i == 1 || nr["is_hidden_v"].to_i == 1) }
          add_rec.call("neighbor_slide")
        end
        if (nb[:facing] + nb[:back]).uniq.any? { |pu| (pr = by_date_unit[[prev_d, pu]]) && (pr["is_high_est"].to_i == 1 || pr["is_hidden_v"].to_i == 1) }
          add_rec.call("facing_back_sync")
        end

        cneg = 0
        nslice = []
        uh.reverse_each do |pr|
          if pr["diff_medals"].to_i < 0
            cneg += 1
            nslice << pr
          else
            break
          end
        end
        if cneg >= 3
          avg_g = nslice.first(3).sum { |x| x["games"].to_i }.to_f / [nslice.first(3).size, 1].max
          add_rec.call("dip_3plus") if avg_g >= 1500
        end

        d_since = 0
        uh.reverse_each do |pr|
          break if pr["is_high_est"].to_i == 1
          d_since += 1
        end
        add_rec.call("island_rotation_5d") if d_since >= 5 && uh.size >= 5

        add_rec.call("corner_unit") if corners.include?(u)
        add_rec.call("corner2_unit") if corner2.include?(u)
        add_rec.call("date_matsu_match") if (u % 10) == d_ending
        add_rec.call("habit_top5") if habit_ranked.include?(u)
      end
    end

    today_rows.each { |r| running_hist[r["unit_no"].to_i] << r }
  end

  calc_stat = ->(arr) {
    n = arr.size
    return { n: 0, edge: nil, high_rate: nil, win_rate: nil } if n == 0
    {
      n: n,
      edge: (arr.sum { |x| x[:edge] } / n).round(1),
      high_rate: (arr.sum { |x| x[:high] }.to_f / n * 100).round(1),
      win_rate: (arr.sum { |x| x[:win] }.to_f / n * 100).round(1)
    }
  }

  hypotheses = buckets.values.map do |b|
    s_all = calc_stat.call(b[:all])
    s_14 = calc_stat.call(b[:r14])
    s_7 = calc_stat.call(b[:r7])

    status = if b[:key] == "fake_trap_avoid"
               (s_all[:edge] && s_all[:edge] <= -30) ? "🛑 回避有効（ハズレ傾向）" : "⚖ 中立"
             elsif s_14[:n] >= 3 && s_14[:edge] && s_14[:edge] >= 120 && (s_all[:edge].nil? || s_14[:edge] > s_all[:edge] + 40)
               "🔥 今効いている（直近上昇）"
             elsif s_all[:n] >= 5 && s_all[:edge] && s_all[:edge] >= 70 && (s_14[:edge].nil? || s_14[:edge] >= 0)
               "✅ 安定有効"
             elsif s_all[:edge] && s_all[:edge] >= 60 && s_14[:n] >= 3 && s_14[:edge] && s_14[:edge] < -40
               "📉 最近鈍化（偏り注意）"
             elsif s_14[:n] >= 3 && s_14[:edge] && s_14[:edge] <= -120
               "⚠ 直近不調"
             else
               "⚖ 中立"
             end

    {
      key: b[:key],
      label: b[:label],
      category: b[:category],
      status: status,
      all_n: s_all[:n],
      all_edge: s_all[:edge],
      all_high_rate: s_all[:high_rate],
      r14_n: s_14[:n],
      r14_edge: s_14[:edge],
      r14_high_rate: s_14[:high_rate],
      r7_n: s_7[:n],
      r7_edge: s_7[:edge]
    }
  end

  hypotheses.sort_by! do |h|
    trap_ord = h[:key] == "fake_trap_avoid" ? 1 : 0
    score_ord = (h[:r14_edge] || 0.0) * 0.6 + (h[:all_edge] || 0.0) * 0.4
    [trap_ord, -score_ord]
  end

  dip_weight_pct = ((final_w["dip_raise"] || 0.0) * 100).round(1)
  rb_weight_pct = (((final_w["rb_quality"] || 0.0) + (final_w["koyaku_hidden"] || 0.0)) * 100).round(1)
  dip_in_top = top_picks.count { |u| u[:stats][:consec_neg_days].to_i >= 3 }
  dip_ratio = top_picks.empty? ? 0.0 : (dip_in_top.to_f / top_picks.size * 100).round(0)
  dip_status = (dip_weight_pct <= 22.5 && dip_ratio <= 60) ? "✅ バランス良好（凹み偏重を抑制済）" : "⚠️ 凹み寄り傾向（REG/据え/並び系と併用推奨）"

  checklist = []
  hot_rules = hypotheses.reject { |h| h[:key] == "fake_trap_avoid" }.select { |h| (h[:r14_edge] || -999) >= 80 || (h[:all_edge] || -999) >= 80 }.first(3)
  hot_rules.each do |hr|
    r14_txt = hr[:r14_edge] ? "直近14日 #{hr[:r14_edge] >= 0 ? '+' : ''}#{hr[:r14_edge]}枚" : "直近サンプル少"
    all_txt = hr[:all_edge] ? "全期間 #{hr[:all_edge] >= 0 ? '+' : ''}#{hr[:all_edge]}枚" : "-"
    checklist << {
      priority: hr[:status].include?("今効いている") ? "最優先" : "重点",
      title: "【#{hr[:category]}】#{hr[:label]}",
      detail: "#{hr[:status]}（#{r14_txt} ／ #{all_txt}）。該当候補を朝イチ〜昼の挙動で最優先チェック。"
    }
  end

  cooling = hypotheses.find { |h| h[:status].include?("鈍化") }
  if cooling
    checklist << {
      priority: "警戒",
      title: "【トレンド変化】「#{cooling[:label]}」が直近14日で鈍化",
      detail: "全期間 #{cooling[:all_edge]}枚 → 直近14日 #{cooling[:r14_edge]}枚。同じ法則に固執せず、他パターン（REG先行・並び・ローテ）へ目線を広げること。"
    }
  end

  checklist << {
    priority: "必須",
    title: "【REG判別基準】REG 1/#{rb_th[:s6].round(0)}〜1/#{rb_th[:s5].round(0)}以下＋#{k_cfg['label']}1/#{k_cfg['hidden_v_max_denom']}以下併用",
    detail: "合算だけ良くBIG偏り（REG設定1水準 1/#{rb_th[:bad].round(0)}〜）の台はフェイク罠の可能性大。予想台の朝イチはREG確率と#{k_cfg['label']}の同時確認を徹底。"
  }

  {
    generated_for: target_str,
    dip_bias_check: {
      dip_weight_pct: dip_weight_pct,
      rb_koyaku_weight_pct: rb_weight_pct,
      top_picks_dip_count: dip_in_top,
      top_picks_total: top_picks.size,
      dip_ratio_pct: dip_ratio,
      status: dip_status
    },
    hypotheses: hypotheses,
    daily_checklist: checklist.first(5)
  }
end

focus_machines = MachineHelper.discover_focus_machines(all_unit_rows, all_picks, CONFIG)
now_str = Time.now.strftime("%Y-%m-%d %H:%M:%S")
target_str = TARGET_DATE.strftime("%Y-%m-%d")
target_dow = DOW_JP[TARGET_DATE.wday]

output_machines = {}
all_eval_logs = []
archive_by_machine = {}
monthly_shards = Hash.new { |h, k| h[k] = { month: k, dates: [], machines: {} } }
sql_lines = ["BEGIN TRANSACTION;"]

focus_machines.each do |machine|
  m_rows = all_unit_rows.select { |r| MachineHelper.normalize_machine_name(r["machine_name"]) == machine }
  next if m_rows.empty?

  dates = m_rows.map { |r| r["date"] }.uniq.sort
  latest_date = dates.last
  active_units = m_rows.select { |r| r["date"] == latest_date }.map { |r| r["unit_no"].to_i }.uniq.sort
  model_key_m, k_cfg_m = koyaku_model_for(machine)
  k_label_m = k_cfg_m ? k_cfg_m["label"] : "推計小役"
  rb_th_m = rb_thresholds(machine)
  archive_days = []

  raw_w = Hash[FEATURE_KEYS.map { |k| [k, 1.0] }]
  eval_records = []

  dates.each_with_index do |d_str, d_idx|
    next if d_idx < 2

    rows_before = m_rows.select { |r| r["date"] < d_str }
    rows_today = m_rows.select { |r| r["date"] == d_str }
    units_today = rows_today.map { |r| r["unit_no"].to_i }.uniq.sort
    next if units_today.size < 2

    feats_map, meta_map = compute_features_empirical(machine, rows_before, d_str, units_today, hall_matsu_score_by_digit, max_hm)
    norm_w = normalize_weights(raw_w)

    raw_sc_map = {}
    units_today.each do |u|
      base = FEATURE_KEYS.sum { |k| feats_map[u][k].to_f * norm_w[k].to_f }
      base -= 0.16 if meta_map[u][:severe_warning]
      raw_sc_map[u] = base
    end

    ranked = units_today.map { |u| [u, raw_sc_map[u], meta_map[u][:severe_warning] ? 1 : 0] }.sort_by { |_, sc, sw| [sw, -sc] }
    pred_rank_map = {}
    ranked.each_with_index { |(u, _, _), idx| pred_rank_map[u] = idx + 1 }

    rs_v = raw_sc_map.values
    rs_m = rs_v.sum / [rs_v.size, 1].max
    rs_s = Math.sqrt(rs_v.sum { |v| (v - rs_m)**2 } / [rs_v.size, 1].max)
    rs_s = 0.05 if rs_s < 0.05

    actual_by_u = {}
    rows_today.each { |r| actual_by_u[r["unit_no"].to_i] = r }

    eval_k = units_today.size <= 4 ? 1 : (units_today.size <= 5 ? 2 : 3)
    top3_u = ranked.first(eval_k).map(&:first)
    pick_limit = units_today.size <= 4 ? 1 : (units_today.size <= 10 ? 3 : 5)
    top5_u = ranked.first([5, units_today.size].min).map(&:first)

    top3_rows = top3_u.map { |u| actual_by_u[u] }.compact
    top5_rows = top5_u.map { |u| actual_by_u[u] }.compact

    mach_avg = (rows_today.sum { |r| r["diff_medals"].to_f } / rows_today.size).round(1)
    t3_avg = (top3_rows.sum { |r| r["diff_medals"].to_f } / [top3_rows.size, 1].max).round(1)
    t5_avg = (top5_rows.sum { |r| r["diff_medals"].to_f } / [top5_rows.size, 1].max).round(1)
    edge = (t3_avg - mach_avg).round(1)
    t3_win = top3_rows.count { |r| r["is_win"].to_i == 1 }
    t3_high = top3_rows.count { |r| r["is_high_est"].to_i == 1 }
    t5_high = top5_rows.count { |r| r["is_high_est"].to_i == 1 }

    before_by_u = Hash.new { |h, k| h[k] = [] }
    rows_before.each { |r| before_by_u[r["unit_no"].to_i] << r }
    prev_d_str = rows_before.last ? rows_before.last["date"] : nil

    picks_detail = ranked.first(pick_limit).each_with_index.map do |(u, rsc, _), r_idx|
      z = (rsc - rs_m) / rs_s
      sc_d = clamp((55.0 + z * 13.5 + (rsc - 0.42) * 20.0).round(1), 20.0, 98.5)
      gr = case sc_d
           when 75..100 then "S"
           when 62...75 then "A"
           when 48...62 then "B"
           else "C"
           end
      uh = before_by_u[u]
      pr = prev_d_str ? uh.reverse.find { |r| r["date"] == prev_d_str } : nil
      rsns = build_reasons_empirical(u, feats_map[u], meta_map[u], uh, pr, machine)
      act = actual_by_u[u] || {}
      act_b = row_prob_bundle(act) || {}
      prev_b = row_prob_bundle(pr)
      prev_7d_series = uh.last(7).map { |x| { date: x["date"], diff: x["diff_medals"].to_i } }
      {
        rank: r_idx + 1,
        unit_no: u,
        score: sc_d,
        grade: gr,
        consec_neg_days: meta_map[u][:consec_neg_days],
        cum3_diff: meta_map[u][:cum3_diff],
        reasons: rsns,
        actual_diff: act["diff_medals"].to_i,
        actual_games: act["games"].to_i,
        actual_bb: act["bb"].to_i,
        actual_rb: act["rb"].to_i,
        actual_bb_denom: act_b[:bb_denom],
        actual_rb_denom: act_b[:rb_denom],
        actual_bb_prob: act_b[:bb_prob] || "-",
        actual_rb_prob: act_b[:rb_prob] || "-",
        actual_gassan: act_b[:gassan] || "-",
        actual_koyaku: act_b[:est_koyaku],
        actual_is_win: act["is_win"].to_i == 1,
        actual_is_high: act["is_high_est"].to_i == 1,
        actual_is_hidden_v: act["is_hidden_v"].to_i == 1,
        actual_is_trap: act["is_trap_fake"].to_i == 1,
        prev_day: prev_b,
        prev_7d_series: prev_7d_series
      }
    end

    prev_day_rows = prev_d_str ? rows_before.select { |r| r["date"] == prev_d_str } : []
    prev_day_top10 = prev_day_rows.sort_by { |r| [-r["diff_medals"].to_i, r["unit_no"].to_i] }.first(10).each_with_index.map do |r, idx|
      b = row_prob_bundle(r)
      b.merge(rank: idx + 1, unit_no: r["unit_no"].to_i, predicted_rank_today: pred_rank_map[r["unit_no"].to_i])
    end

    today_actual_top10 = rows_today.sort_by { |r| [-r["diff_medals"].to_i, r["unit_no"].to_i] }.first(10).each_with_index.map do |r, idx|
      b = row_prob_bundle(r)
      b.merge(rank: idx + 1, unit_no: r["unit_no"].to_i, predicted_rank_today: pred_rank_map[r["unit_no"].to_i])
    end

    eval_rec = {
      date: d_str,
      dow: DOW_JP[Date.parse(d_str).wday],
      machine_name: machine,
      eval_top_k: eval_k,
      top3_units: top3_u,
      top3_avg_diff: t3_avg,
      machine_avg_diff: mach_avg,
      edge_medals: edge,
      top3_win_count: t3_win,
      top3_high_count: t3_high,
      top5_avg_diff: t5_avg,
      top5_high_count: t5_high
    }
    eval_records << eval_rec
    all_eval_logs << eval_rec
    archive_days << eval_rec.merge(
      koyaku_label: k_label_m,
      koyaku_good_th: k_cfg_m ? k_cfg_m["hidden_v_max_denom"] : nil,
      rb_good_th: rb_th_m[:s5],
      prev_date: prev_d_str,
      picks: picks_detail,
      prev_day_top10: prev_day_top10,
      today_actual_top10: today_actual_top10,
      pred_rank_map: pred_rank_map
    )

    sql_lines << <<~SQL
      INSERT INTO prediction_evaluations (
        target_date, machine_name, top3_units, top3_avg_diff, machine_avg_diff,
        edge_medals, top3_win_count, top3_high_count, top5_avg_diff, top5_high_count, evaluated_at
      ) VALUES (
        #{sql_escape(d_str)}, #{sql_escape(machine)}, #{sql_escape(top3_u.join(','))},
        #{t3_avg}, #{mach_avg}, #{edge}, #{t3_win}, #{t3_high}, #{t5_avg}, #{t5_high}, #{sql_escape(now_str)}
      )
      ON CONFLICT(target_date, machine_name) DO UPDATE SET
        top3_units=excluded.top3_units,
        top3_avg_diff=excluded.top3_avg_diff,
        machine_avg_diff=excluded.machine_avg_diff,
        edge_medals=excluded.edge_medals,
        top3_win_count=excluded.top3_win_count,
        top3_high_count=excluded.top3_high_count,
        top5_avg_diff=excluded.top5_avg_diff,
        top5_high_count=excluded.top5_high_count,
        evaluated_at=excluded.evaluated_at;
    SQL

    winners = rows_today.select { |r| r["is_high_est"].to_i == 1 || (r["diff_medals"].to_i >= 1000 && r["is_trap_fake"].to_i == 0) }
    losers = rows_today - winners
    if !winners.empty? && !losers.empty?
      lr = 0.22
      decay = 0.03
      FEATURE_KEYS.each do |k|
        w_mean = winners.sum { |r| feats_map[r["unit_no"].to_i][k].to_f } / winners.size
        l_mean = losers.sum { |r| feats_map[r["unit_no"].to_i][k].to_f } / losers.size
        signal = w_mean - l_mean
        raw_w[k] = clamp(raw_w[k] * (1.0 - decay) + lr * signal * 2.2, 0.25, 2.5)
      end
    end
  end

  final_w = normalize_weights(raw_w)
  eval_days = eval_records.size
  eval_k_machine = active_units.size <= 4 ? 1 : (active_units.size <= 5 ? 2 : 3)
  total_eval_picks = eval_records.sum { |e| [e[:top3_units].size, 1].max }
  avg_edge = eval_days > 0 ? (eval_records.sum { |e| e[:edge_medals] } / eval_days).round(1) : 0.0
  t3_win_rate = total_eval_picks > 0 ? (eval_records.sum { |e| e[:top3_win_count] }.to_f / total_eval_picks * 100).round(1) : 0.0
  t3_high_rate = total_eval_picks > 0 ? (eval_records.sum { |e| e[:top3_high_count] }.to_f / total_eval_picks * 100).round(1) : 0.0

  top_factors = final_w.sort_by { |_, v| -v }.first(3).map { |k, v| "#{FEATURE_LABELS[k]}(#{(v * 100).round(0)}%)" }.join("・")
  edge_str = avg_edge >= 0 ? "+#{avg_edge}枚" : "#{avg_edge}枚"
  top_lbl = eval_k_machine == 1 ? "本命(TOP1)" : "TOP#{eval_k_machine}"
  insight = if eval_days > 0
              "#{CONFIG['store_short_name'] || CONFIG['store_name']}（#{ERA_SHORT}〜）の#{eval_days}日REG重視・凹み偏重抑制モデル検証：#{top_factors}が有効。予想#{top_lbl}勝率#{t3_win_rate}%・REG裏付け高設定率#{t3_high_rate}%・機種平均比 #{edge_str}。"
            else
              "データ蓄積中（#{dates.size}営業日分取得済・3営業日以上でウォークフォワード検証が自動開始します）。"
            end

  sql_lines << <<~SQL
    INSERT INTO model_weights_v2 (
      machine_name, weights_json, eval_days, avg_edge_medals, top3_win_rate, top3_high_rate, learned_insight, updated_at
    ) VALUES (
      #{sql_escape(machine)}, #{sql_escape(JSON.generate(final_w))},
      #{eval_days}, #{avg_edge}, #{t3_win_rate}, #{t3_high_rate}, #{sql_escape(insight)}, #{sql_escape(now_str)}
    )
    ON CONFLICT(machine_name) DO UPDATE SET
      weights_json=excluded.weights_json,
      eval_days=excluded.eval_days,
      avg_edge_medals=excluded.avg_edge_medals,
      top3_win_rate=excluded.top3_win_rate,
      top3_high_rate=excluded.top3_high_rate,
      learned_insight=excluded.learned_insight,
      updated_at=excluded.updated_at;
  SQL

  today_feats, today_meta = compute_features_empirical(machine, m_rows, target_str, active_units, hall_matsu_score_by_digit, max_hm)
  by_unit = Hash.new { |h, k| h[k] = [] }
  m_rows.each { |r| by_unit[r["unit_no"].to_i] << r }

  raw_scores = active_units.map do |u|
    sc = FEATURE_KEYS.sum { |k| today_feats[u][k].to_f * final_w[k].to_f }
    sc -= 0.16 if today_meta[u][:severe_warning]
    [u, sc]
  end.to_h
  rs_vals = raw_scores.values
  rs_mean = rs_vals.sum / [rs_vals.size, 1].max
  rs_std = Math.sqrt(rs_vals.sum { |v| (v - rs_mean)**2 } / [rs_vals.size, 1].max)
  rs_std = 0.05 if rs_std < 0.05

  layout = RULES.dig("island_layouts", machine) || {}
  corners = layout["corners"] || [active_units.first, active_units.last].compact

  unit_preds = active_units.map do |u|
    feats = today_feats[u]
    meta = today_meta[u]
    uhist = by_unit[u]
    prev_r = uhist.find { |r| r["date"] == latest_date }
    prev_b = row_prob_bundle(prev_r) || {}

    z = (raw_scores[u] - rs_mean) / rs_std
    sc_display = clamp((55.0 + z * 13.5 + (raw_scores[u] - 0.42) * 20.0).round(1), 15.0, 98.5)
    sc_display = [sc_display, 47.9].min if meta[:severe_warning]

    rank_grade = case sc_display
                 when 75..100 then "S"
                 when 62...75 then "A"
                 when 48...62 then "B"
                 else "C"
                 end

    reasons = build_reasons_empirical(u, feats, meta, uhist, prev_r, machine)
    avg_diff_all = uhist.empty? ? 0 : (uhist.sum { |r| r["diff_medals"].to_f } / uhist.size).round(0)
    win_cnt = uhist.count { |r| r["is_win"].to_i == 1 }
    high_cnt = uhist.count { |r| r["is_high_est"].to_i == 1 }
    hidden_v_cnt = uhist.count { |r| r["is_hidden_v"].to_i == 1 }

    recent7_asc = uhist.last(7).map { |r| row_prob_bundle(r) }
    recent5_desc = uhist.last(5).reverse.map { |r| row_prob_bundle(r) }

    {
      unit_no: u,
      matsu: u % 10,
      is_corner: corners.include?(u),
      score: sc_display,
      grade: rank_grade,
      severe_warning: meta[:severe_warning],
      features: feats,
      tags: meta[:tags],
      warnings: meta[:warnings],
      reasons: reasons,
      koyaku_label: k_label_m,
      stats: {
        days: uhist.size,
        avg_diff: avg_diff_all,
        cum3_diff: meta[:cum3_diff],
        consec_neg_days: meta[:consec_neg_days],
        neg_streak_cum_diff: meta[:neg_streak_cum_diff],
        neg_streak_avg_games: meta[:neg_streak_avg_games],
        days_since_high: meta[:days_since_high],
        win_days: win_cnt,
        win_rate: uhist.empty? ? 0.0 : (win_cnt.to_f / uhist.size * 100).round(1),
        high_est_days: high_cnt,
        hidden_v_days: hidden_v_cnt,
        latest_date: prev_r ? prev_r["date"] : nil,
        latest_diff: prev_r ? prev_r["diff_medals"].to_i : nil,
        latest_games: prev_r ? prev_r["games"].to_i : nil,
        latest_payout_rate: prev_b[:payout_rate],
        latest_bb: prev_r ? prev_r["bb"].to_i : nil,
        latest_rb: prev_r ? prev_r["rb"].to_i : nil,
        latest_bb_denom: prev_b[:bb_denom],
        latest_rb_denom: prev_b[:rb_denom],
        latest_bb_prob: prev_b[:bb_prob] || "-",
        latest_rb_prob: prev_b[:rb_prob] || "-",
        latest_gassan: prev_b[:gassan] || "-",
        latest_gassan_denom: prev_b[:gassan_denom],
        latest_koyaku: prev_b[:est_koyaku],
        latest_is_high: prev_b[:is_high] == true,
        latest_is_hidden_v: prev_b[:is_hidden_v] == true,
        latest_is_trap: prev_b[:is_trap] == true
      },
      recent_5_days: recent5_desc,
      recent_7_days: recent7_asc
    }
  end

  unit_preds.sort_by! { |p| [p[:severe_warning] ? 1 : 0, -p[:score], -p[:stats][:avg_diff], p[:unit_no]] }
  unit_preds.each_with_index { |p, idx| p[:rank] = idx + 1 }

  top_pick_count = active_units.size <= 4 ? 1 : (active_units.size <= 10 ? 3 : 5)
  clean_pool = unit_preds.select { |u| u[:warnings].empty? }
  top_picks = clean_pool.size >= top_pick_count ? clean_pool.first(top_pick_count) : unit_preds.first(top_pick_count)
  top_pick_nos = top_picks.map { |u| u[:unit_no] }

  caution_units = unit_preds
                  .reject { |u| top_pick_nos.include?(u[:unit_no]) }
                  .select { |u| !u[:warnings].empty? }
                  .sort_by { |u| [u[:severe_warning] ? 0 : 1, u[:score], u[:unit_no]] }

  if caution_units.empty?
    caution_units = unit_preds
                    .reject { |u| top_pick_nos.include?(u[:unit_no]) }
                    .last([3, [active_units.size - top_pick_nos.size, 0].max].min)
                    .reverse
                    .map { |u| u.merge(warnings: ["総合スコア下位（根拠薄・回避推奨）"]) }
  end

  unit_preds.each do |p|
    sql_lines << <<~SQL
      INSERT INTO unit_predictions_v2 (
        target_date, machine_name, unit_no, rank_in_machine, total_score,
        features_json, warnings_json, reasons, predicted_at
      ) VALUES (
        #{sql_escape(target_str)}, #{sql_escape(machine)}, #{p[:unit_no]}, #{p[:rank]}, #{p[:score]},
        #{sql_escape(JSON.generate(p[:features]))}, #{sql_escape(JSON.generate(p[:warnings]))},
        #{sql_escape(p[:reasons].join(' / '))}, #{sql_escape(now_str)}
      )
      ON CONFLICT(target_date, machine_name, unit_no) DO UPDATE SET
        rank_in_machine=excluded.rank_in_machine,
        total_score=excluded.total_score,
        features_json=excluded.features_json,
        warnings_json=excluded.warnings_json,
        reasons=excluded.reasons,
        predicted_at=excluded.predicted_at;
    SQL
  end

  rule_audit = compute_daily_rule_audit(machine, m_rows, final_w, top_picks, target_str, active_units)

  matrix_dates = dates.reverse.first(35)
  m_grid = {}
  m_rows_by_date = Hash.new { |h, k| h[k] = [] }
  m_rows.each do |r|
    d = r["date"]
    u = r["unit_no"].to_i
    m_grid[[d, u]] = r["diff_medals"].to_i
    m_rows_by_date[d] << r
  end
  matrix_day_avg = matrix_dates.map do |d|
    rs = m_rows_by_date[d]
    rs.empty? ? nil : (rs.sum { |x| x["diff_medals"].to_f } / rs.size).round(0)
  end
  matrix_day_pos = matrix_dates.map do |d|
    rs = m_rows_by_date[d]
    rs.empty? ? "-" : "#{rs.count { |x| x['diff_medals'].to_i > 0 }}/#{rs.size}"
  end
  matrix_rows = active_units.map do |u|
    uh = m_rows.select { |r| r["unit_no"].to_i == u }
    sum_all = uh.sum { |r| r["diff_medals"].to_i }
    avg_all = uh.empty? ? 0 : (sum_all.to_f / uh.size).round(0)
    pos_rate = uh.empty? ? 0.0 : (uh.count { |r| r["diff_medals"].to_i > 0 }.to_f / uh.size * 100).round(1)
    {
      unit_no: u,
      sum_all: sum_all,
      avg_all: avg_all,
      pos_rate: pos_rate,
      diffs: matrix_dates.map { |d| m_grid.key?([d, u]) ? m_grid[[d, u]] : nil }
    }
  end

  # Auto-chunk large machines (e.g., 52 units of キングハナハナ) into tidy 10-unit rows when no physical layout exists
  default_rows = active_units.each_slice(10).to_a
  default_row_names = default_rows.each_with_index.map { |sl, idx| "ブロック#{idx + 1}（#{sl.first}〜#{sl.last}番）" }

  output_machines[machine] = {
    machine_name: machine,
    short_name: MachineHelper.short_name(machine),
    category: MachineHelper.machine_category(machine),
    unit_count: active_units.size,
    unit_range: "#{active_units.first}〜#{active_units.last}",
    island_rows: layout["rows"] || default_rows,
    island_row_names: layout["row_names"] || default_row_names,
    latest_unit_date: latest_date,
    koyaku_model_key: model_key_m,
    koyaku_model_label: k_cfg_m ? k_cfg_m["display_label"] : nil,
    koyaku_label: k_label_m,
    koyaku_good_th: k_cfg_m ? k_cfg_m["hidden_v_max_denom"] : nil,
    rb_good_th: rb_th_m[:s5],
    is_fallback_model: k_cfg_m ? (k_cfg_m["is_fallback"] == true) : true,
    top_pick_count: top_pick_count,
    top_picks: top_picks,
    caution_units: caution_units,
    all_units_by_number: unit_preds.sort_by { |p| p[:unit_no] },
    all_units_by_rank: unit_preds,
    daily_matrix: {
      dates: matrix_dates,
      dows: matrix_dates.map { |d| DOW_JP[Date.parse(d).wday] },
      day_avg: matrix_day_avg,
      day_pos: matrix_day_pos,
      rows: matrix_rows
    },
    rule_audit: rule_audit,
    learning: {
      eval_days: eval_days,
      eval_top_k: eval_k_machine,
      avg_edge_medals: avg_edge,
      top3_win_rate: t3_win_rate,
      top3_high_rate: t3_high_rate,
      learned_insight: insight,
      weights: FEATURE_KEYS.map { |k| { key: k, label: FEATURE_LABELS[k], pct: (final_w[k] * 100).round(1) } }.sort_by { |w| -w[:pct] },
      streak_stats: compute_streak_stats(m_rows),
      recent_evaluations: eval_records.reverse.first(20)
    }
  }

  cum_edge = 0.0
  curve = eval_records.map do |e|
    cum_edge = (cum_edge + e[:edge_medals].to_f).round(1)
    { date: e[:date], edge: e[:edge_medals], cum_edge: cum_edge }
  end
  last7 = eval_records.last(7)
  last30 = eval_records.last(30)
  last7_picks = last7.sum { |e| [e[:top3_units].size, 1].max }
  last30_picks = last30.sum { |e| [e[:top3_units].size, 1].max }

  # Build compact per-unit map for ALL dates (used for monthly JSON shards covering the entire 1-year period)
  all_compact_units_by_date = {}
  m_rows_by_date.each do |d_k, d_rs|
    all_compact_units_by_date[d_k] = d_rs.sort_by { |r| r["unit_no"].to_i }.map do |r|
      b = row_prob_bundle(r)
      {
        u: r["unit_no"].to_i,
        d: b[:diff],
        g: b[:games],
        pr: b[:payout_rate],
        bb: b[:bb],
        rb: b[:rb],
        bp: b[:bb_prob],
        rp: b[:rb_prob],
        rd: b[:rb_denom],
        gs: b[:gassan],
        ek: b[:est_koyaku],
        hi: b[:is_high] ? 1 : 0,
        hv: b[:is_hidden_v] ? 1 : 0,
        tr: b[:is_trap] ? 1 : 0
      }
    end
  end

  # Populate monthly JSON shards for EVERY month this machine has data
  sorted_m_dates = dates.sort
  m_months = sorted_m_dates.map { |d| d[0, 7] }.uniq.sort.reverse
  archive_days_by_ym = Hash.new { |h, k| h[k] = [] }
  archive_days.each { |ad| archive_days_by_ym[ad[:date][0, 7]] << ad }

  m_months.each do |ym|
    ym_dates_asc = sorted_m_dates.select { |d| d.start_with?("#{ym}-") }
    ym_dates_desc = ym_dates_asc.reverse
    next if ym_dates_desc.empty?

    # Include the single operating day immediately before the 1st operating day of this month
    # so "前日全台(台番順)" works cleanly on the very first day of every month.
    first_idx = sorted_m_dates.index(ym_dates_asc.first)
    prev_op_date = (first_idx && first_idx > 0) ? sorted_m_dates[first_idx - 1] : nil
    shard_unit_dates = prev_op_date ? (ym_dates_desc + [prev_op_date]) : ym_dates_desc
    shard_units_map = {}
    shard_unit_dates.each do |dk|
      shard_units_map[dk] = all_compact_units_by_date[dk] if all_compact_units_by_date.key?(dk)
    end

    ym_units = ym_dates_asc.flat_map { |d| (m_rows_by_date[d] || []).map { |r| r["unit_no"].to_i } }.uniq.sort
    ym_day_avg = ym_dates_desc.map do |d|
      rs = m_rows_by_date[d]
      rs.empty? ? nil : (rs.sum { |x| x["diff_medals"].to_f } / rs.size).round(0)
    end
    ym_day_pos = ym_dates_desc.map do |d|
      rs = m_rows_by_date[d]
      rs.empty? ? "-" : "#{rs.count { |x| x['diff_medals'].to_i > 0 }}/#{rs.size}"
    end
    ym_matrix_rows = ym_units.map do |u|
      diffs_arr = ym_dates_desc.map { |d| m_grid.key?([d, u]) ? m_grid[[d, u]] : nil }
      present = diffs_arr.compact
      sum_p = present.sum
      avg_p = present.empty? ? 0 : (sum_p.to_f / present.size).round(0)
      pos_p = present.empty? ? 0.0 : (present.count { |v| v > 0 }.to_f / present.size * 100).round(1)
      {
        unit_no: u,
        sum_all: sum_p,
        avg_all: avg_p,
        pos_rate: pos_p,
        diffs: diffs_arr
      }
    end

    monthly_shards[ym][:dates] |= ym_dates_desc
    monthly_shards[ym][:machines][machine] = {
      days: archive_days_by_ym[ym].reverse,
      units_by_date: shard_units_map,
      matrix: {
        dates: ym_dates_desc,
        dows: ym_dates_desc.map { |d| DOW_JP[Date.parse(d).wday] },
        day_avg: ym_day_avg,
        day_pos: ym_day_pos,
        rows: ym_matrix_rows
      }
    }
  end

  # Inline ONLY the latest month in history_archive.json for ultra-fast initial mobile load;
  # older months (back to 2025-12) are lazy-loaded on demand from /data/months/YYYY-MM.json!
  latest_ym_m = m_months.first
  inline_shard = latest_ym_m ? monthly_shards[latest_ym_m][:machines][machine] : nil

  archive_by_machine[machine] = {
    machine_name: machine,
    short_name: MachineHelper.short_name(machine),
    category: MachineHelper.machine_category(machine),
    koyaku_label: k_label_m,
    koyaku_good_th: k_cfg_m ? k_cfg_m["hidden_v_max_denom"] : nil,
    rb_good_th: rb_th_m[:s5],
    latest_unit_date: latest_date,
    summary: {
      eval_days: eval_days,
      eval_top_k: eval_k_machine,
      avg_edge_medals: avg_edge,
      cum_edge_medals: cum_edge,
      top3_win_rate: t3_win_rate,
      top3_high_rate: t3_high_rate,
      last7_edge: last7.empty? ? 0.0 : (last7.sum { |e| e[:edge_medals] } / last7.size).round(1),
      last7_win_rate: last7_picks > 0 ? (last7.sum { |e| e[:top3_win_count] }.to_f / last7_picks * 100).round(1) : 0.0,
      last30_edge: last30.empty? ? 0.0 : (last30.sum { |e| e[:edge_medals] } / last30.size).round(1),
      last30_win_rate: last30_picks > 0 ? (last30.sum { |e| e[:top3_win_count] }.to_f / last30_picks * 100).round(1) : 0.0
    },
    cum_edge_curve: curve,
    eval_logs: eval_records.reverse,
    units_by_date: inline_shard ? inline_shard[:units_by_date] : {},
    days: inline_shard ? inline_shard[:days] : []
  }
end

sql_lines << "COMMIT;"
run_sql(sql_lines.join("\n"))

# Write monthly JSON shards under web/data/months/YYYY-MM.json + manifest index.json
FileUtils.mkdir_p(WEB_MONTHS_DIR)
available_months = []
monthly_shards.keys.sort.reverse.each do |ym|
  sh = monthly_shards[ym]
  sh_dates = sh[:dates].uniq.sort.reverse
  shard_out = {
    month: ym,
    generated_at: now_str,
    dates: sh_dates,
    machines: sh[:machines]
  }
  File.write(File.join(WEB_MONTHS_DIR, "#{ym}.json"), JSON.generate(shard_out))
  available_months << {
    month: ym,
    days: sh_dates.size,
    first_date: sh_dates.last,
    last_date: sh_dates.first
  }
end
# Clean up stale monthly files no longer in range
Dir.glob(File.join(WEB_MONTHS_DIR, "*.json")).each do |fpath|
  bname = File.basename(fpath)
  next if bname == "index.json"
  ym_name = bname.sub(/\.json\z/, "")
  File.delete(fpath) unless monthly_shards.key?(ym_name)
end
File.write(
  File.join(WEB_MONTHS_DIR, "index.json"),
  JSON.generate({ generated_at: now_str, era_start_date: ERA_START, months: available_months })
)
inline_months_list = available_months.first ? [available_months.first[:month]] : []

hall_latest_row = query_json("SELECT date, dow, total_diff, avg_diff FROM daily_results WHERE date >= '#{ERA_START}' ORDER BY date DESC LIMIT 1;").first
x_latest_row = query_json("SELECT posted_at, author_name, is_urajima FROM x_posts ORDER BY posted_at DESC LIMIT 1;").first
x_mgr_row = query_json("SELECT posted_at FROM x_posts WHERE is_urajima = 1 ORDER BY posted_at DESC LIMIT 1;").first
line_latest_row = begin
  query_json("SELECT sent_date, sent_time, target_date FROM line_messages ORDER BY sent_date DESC, sent_time DESC LIMIT 1;").first
rescue SystemExit
  nil
end

closed_days_path = File.join(DATA_DIR, "closed_days.json")
closed_days_list = begin
  if File.exist?(closed_days_path)
    parsed_cd = JSON.parse(File.read(closed_days_path, encoding: "UTF-8"))
    Array(parsed_cd["closed_days"]).select { |c| c.is_a?(Hash) && c["date"].to_s =~ /\A\d{4}-\d{2}-\d{2}\z/ }.sort_by { |c| c["date"] }
  else
    []
  end
rescue StandardError
  []
end
closed_days_map = closed_days_list.each_with_object({}) { |c, h| h[c["date"]] = c }

hall_latest_date = hall_latest_row ? hall_latest_row["date"] : nil
units_by_machine = {}
focus_machines.each { |m| units_by_machine[m] = output_machines[m] ? output_machines[m][:latest_unit_date] : nil }
unit_dates_vals = units_by_machine.values.compact
units_all_synced = !hall_latest_date.nil? && !units_by_machine.empty? && units_by_machine.values.all? { |d| d == hall_latest_date }

yesterday_str = (TARGET_DATE - 1).strftime("%Y-%m-%d")
expected_op_date = TARGET_DATE - 1
14.times do
  break unless closed_days_map.key?(expected_op_date.strftime("%Y-%m-%d"))
  expected_op_date -= 1
end
expected_latest_operating_date = expected_op_date.strftime("%Y-%m-%d")
today_closed_entry = closed_days_map[target_str]
yesterday_closed_entry = closed_days_map[yesterday_str]
recent_closed_after_hall = closed_days_list.select do |c|
  (!hall_latest_date || c["date"] > hall_latest_date) && c["date"] <= target_str
end
hall_is_up_to_date = !hall_latest_date.nil? && hall_latest_date >= expected_latest_operating_date

data_freshness = {
  target_date: target_str,
  target_dow: target_dow,
  generated_at: now_str,
  hall_latest_date: hall_latest_date,
  hall_latest_dow: hall_latest_row ? hall_latest_row["dow"] : nil,
  expected_latest_operating_date: expected_latest_operating_date,
  hall_is_up_to_date: hall_is_up_to_date,
  today_is_closed: !today_closed_entry.nil?,
  today_closed_reason: today_closed_entry ? today_closed_entry["reason"] : nil,
  yesterday_is_closed: !yesterday_closed_entry.nil?,
  yesterday_closed_date: yesterday_closed_entry ? yesterday_str : nil,
  yesterday_closed_reason: yesterday_closed_entry ? yesterday_closed_entry["reason"] : nil,
  recent_closed_days_after_hall: recent_closed_after_hall,
  closed_days: closed_days_list,
  units_by_machine: units_by_machine,
  units_min_date: unit_dates_vals.min,
  units_max_date: unit_dates_vals.max,
  units_all_synced: units_all_synced,
  x_latest_posted_at: x_latest_row ? x_latest_row["posted_at"] : nil,
  x_manager_latest_posted_at: x_mgr_row ? x_mgr_row["posted_at"] : nil,
  x_urajima_latest_posted_at: x_mgr_row ? x_mgr_row["posted_at"] : nil,
  line_latest_sent_at: line_latest_row ? "#{line_latest_row['sent_date']} #{line_latest_row['sent_time']}" : nil,
  line_latest_target_date: line_latest_row ? line_latest_row["target_date"] : nil
}

payload = {
  store_name: CONFIG["store_name"],
  era_start_date: ERA_START,
  target_date: target_str,
  target_dow: target_dow,
  generated_at: now_str,
  data_driven_mode: true,
  data_freshness: data_freshness,
  available_months: available_months,
  unit_data_coverage: {
    total_rows: all_unit_rows.size,
    distinct_dates: all_unit_rows.map { |r| r["date"] }.uniq.size,
    oldest_date: all_unit_rows.first ? all_unit_rows.first["date"] : nil,
    latest_date: all_unit_rows.last ? all_unit_rows.last["date"] : nil
  },
  machines: output_machines,
  all_evaluations: all_eval_logs.sort_by { |e| [e[:date], e[:machine_name]] }.reverse
}

File.write(File.join(DATA_DIR, "latest_unit_analysis.json"), JSON.pretty_generate(payload))

archive_payload = {
  store_name: CONFIG["store_name"],
  store_short_name: CONFIG["store_short_name"] || CONFIG["store_name"],
  era_start_date: ERA_START,
  era_label: CONFIG["era_label"],
  target_date: target_str,
  generated_at: now_str,
  data_freshness: data_freshness,
  closed_days: closed_days_list,
  machine_order: focus_machines,
  available_months: available_months,
  inline_months: inline_months_list,
  all_dates: all_eval_logs.map { |e| e[:date] }.uniq.sort.reverse,
  machines: archive_by_machine
}
File.write(File.join(DATA_DIR, "history_archive.json"), JSON.generate(archive_payload))

summary = {}
output_machines.each do |m, info|
  tp_nos = info[:top_picks].map { |u| u[:unit_no] }
  cu_nos = info[:caution_units].map { |u| u[:unit_no] }
  summary[m] = {
    unit_count: info[:unit_count],
    koyaku_model: info[:koyaku_model_key],
    is_fallback: info[:is_fallback_model],
    top_units: info[:top_picks].map { |u| "#{u[:unit_no]}番(#{u[:grade]}:#{u[:score]})" },
    overlap_check: (tp_nos & cu_nos),
    eval_days: info[:learning][:eval_days],
    avg_edge_medals: info[:learning][:avg_edge_medals]
  }
end

puts JSON.pretty_generate(summary)
