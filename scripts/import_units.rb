#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "open3"
require "fileutils"
require_relative "machine_helper"

ROOT = File.expand_path("..", __dir__)
DATA_DIR = File.join(ROOT, "data")
DB_PATH = File.join(DATA_DIR, "history.sqlite3")
CONFIG = JSON.parse(File.read(File.join(ROOT, "config.json"), encoding: "UTF-8"))
RULES = JSON.parse(File.read(File.join(DATA_DIR, "custom_rules.json"), encoding: "UTF-8"))
ERA_START = CONFIG["era_start_date"] || "2026-09-01"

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

def parse_denom(str)
  return nil if str.nil?
  s = str.to_s.strip
  return Regexp.last_match(1).to_f if s =~ /1\/(\d+(?:\.\d+)?)/
  nil
end

def parse_rate(str)
  return nil if str.nil?
  s = str.to_s.gsub("%", "").strip
  return nil if s.empty? || s == "-"
  s.to_f
end

# Calibrated reverse-calculation of normal-game koyaku (bell for Hanahana / grape for Juggler)
def calc_est_koyaku(machine, diff, games, bb, rb)
  return nil if games < 500
  _, m = MachineHelper.resolve_koyaku_model(machine, RULES)
  return nil unless m

  koyaku_medals = diff.to_f - (bb * m["bb_net"].to_f) - (rb * m["rb_net"].to_f) + (games * m["cost_per_game"].to_f)
  koyaku_count = koyaku_medals / m["payout"].to_f
  return nil if koyaku_count <= 10.0

  denom = games.to_f / koyaku_count
  return nil if denom < 3.0 || denom > 20.0
  denom.round(2)
end

# Model-driven REG-weighted high-setting / hidden-V / fake-trap classifier
# Uses per-machine specs in data/custom_rules.json so every Hanahana & Juggler variant
# is judged against its own exact bell/grape & REG probabilities.
def classify_signals(machine, diff, games, gassan_d, rb_d, koyaku_d)
  _, m = MachineHelper.resolve_koyaku_model(machine, RULES)
  return [0, 0, 0] unless m

  min_g = (m["min_games"] || 3000).to_i
  hid_max = (m["hidden_v_max_denom"] || 7.10).to_f
  trap_min = (m["trap_min_denom"] || 7.60).to_f
  s1_k = (m["setting_1_koyaku"] || trap_min).to_f
  s6_k = (m["setting_6_koyaku"] || hid_max).to_f

  rb_s5 = (m["rb_s5"] || 300.0).to_f
  rb_s4 = (m["rb_s4"] || 340.0).to_f
  rb_bad = (m["rb_bad"] || 420.0).to_f
  gas_good = (m["gassan_good"] || 145.0).to_f
  gas_strong = (m["gassan_strong"] || 135.0).to_f

  # Mildly relaxed thresholds for combined REG+koyaku verification
  k_trap_combo = ((s1_k + hid_max) / 2.0).round(2)
  k_good_combo = (hid_max + (s1_k - s6_k) * 0.35).round(2)
  rb_hidden_cap = (rb_s5 * 1.02).round(1)
  rb_high_cap = (rb_s4 * 1.08).round(1)
  rb_koyaku_support_cap = (rb_bad * 0.90).round(1)

  is_trap = 0
  if (games >= min_g && diff >= 500 && koyaku_d && koyaku_d >= trap_min) ||
     (games >= 3500 && diff >= 800 && (rb_d.nil? || rb_d >= rb_bad) && (koyaku_d.nil? || koyaku_d >= k_trap_combo))
    is_trap = 1
  end

  is_hidden_v = 0
  if is_trap == 0
    if (games >= min_g && koyaku_d && koyaku_d <= hid_max && diff <= 250) ||
       (games >= 3500 && rb_d && rb_d <= rb_hidden_cap && diff <= 300 && (koyaku_d.nil? || koyaku_d <= k_good_combo))
      is_hidden_v = 1
    end
  end

  is_high = 0
  if is_trap == 0
    if (games >= 3000 && rb_d && rb_d <= rb_s5 && ((gassan_d && gassan_d <= gas_good) || (koyaku_d && koyaku_d <= k_good_combo) || diff >= 350)) ||
       (games >= 3000 && koyaku_d && koyaku_d <= hid_max && diff >= 300 && (rb_d.nil? || rb_d <= rb_koyaku_support_cap)) ||
       (games >= 3000 && gassan_d && gassan_d <= gas_strong && rb_d && rb_d <= rb_s4 && diff >= 800) ||
       (games >= 2000 && diff >= 1800 && rb_d && rb_d <= rb_high_cap)
      is_high = 1
    end
  end

  [is_high, is_hidden_v, is_trap]
end

FileUtils.mkdir_p(DATA_DIR)
run_sql(<<~SQL)
  CREATE TABLE IF NOT EXISTS unit_daily_results (
    date TEXT NOT NULL,
    machine_name TEXT NOT NULL,
    unit_no INTEGER NOT NULL,
    diff_medals INTEGER NOT NULL,
    games INTEGER NOT NULL,
    payout_rate REAL,
    bb INTEGER NOT NULL,
    rb INTEGER NOT NULL,
    gassan_str TEXT,
    gassan_denom REAL,
    bb_denom REAL,
    rb_denom REAL,
    is_win INTEGER NOT NULL DEFAULT 0,
    is_high_est INTEGER NOT NULL DEFAULT 0,
    est_koyaku_denom REAL,
    is_hidden_v INTEGER NOT NULL DEFAULT 0,
    is_trap_fake INTEGER NOT NULL DEFAULT 0,
    fetched_at TEXT,
    PRIMARY KEY (date, machine_name, unit_no)
  );
  CREATE INDEX IF NOT EXISTS idx_udr_machine_date ON unit_daily_results(machine_name, date);
  CREATE INDEX IF NOT EXISTS idx_udr_machine_unit ON unit_daily_results(machine_name, unit_no);
SQL

existing_cols = run_sql("PRAGMA table_info(unit_daily_results);").lines.map { |l| l.split("|")[1].to_s.strip }
{
  "est_koyaku_denom" => "REAL",
  "is_hidden_v" => "INTEGER NOT NULL DEFAULT 0",
  "is_trap_fake" => "INTEGER NOT NULL DEFAULT 0"
}.each do |col, col_type|
  next if existing_cols.include?(col)
  run_sql("ALTER TABLE unit_daily_results ADD COLUMN #{col} #{col_type};")
end

def build_model_audit(machine_names)
  assignments = {}
  unmapped = []
  machine_names.uniq.sort.each do |mn|
    key, m = MachineHelper.resolve_koyaku_model(mn, RULES)
    assignments[mn] = {
      model_key: key,
      display_label: m ? m["display_label"] : nil,
      koyaku_label: m ? m["label"] : nil,
      payout: m ? m["payout"] : nil,
      is_fallback: m ? (m["is_fallback"] == true) : true
    }
    unmapped << mn if m.nil? || m["is_fallback"] == true
  end
  [assignments, unmapped]
end

if ARGV.include?("--reclassify")
  rows = query_json("SELECT date, machine_name, unit_no, diff_medals, games, bb, rb, gassan_denom, bb_denom, rb_denom FROM unit_daily_results;")
  sql_lines = ["BEGIN TRANSACTION;"]
  updated = 0
  seen_machines = []
  rows.each do |r|
    mn = MachineHelper.normalize_machine_name(r["machine_name"])
    seen_machines << mn
    g = r["games"].to_i
    bb = r["bb"].to_i
    rb = r["rb"].to_i
    diff = r["diff_medals"].to_i
    gassan_d = r["gassan_denom"] ? r["gassan_denom"].to_f : ((bb + rb) > 0 && g > 0 ? (g.to_f / (bb + rb)).round(1) : nil)
    bb_d = r["bb_denom"] ? r["bb_denom"].to_f : (bb > 0 && g > 0 ? (g.to_f / bb).round(1) : nil)
    rb_d = r["rb_denom"] ? r["rb_denom"].to_f : (rb > 0 && g > 0 ? (g.to_f / rb).round(1) : nil)
    koyaku_d = calc_est_koyaku(mn, diff, g, bb, rb)
    is_high, is_hidden_v, is_trap = classify_signals(mn, diff, g, gassan_d, rb_d, koyaku_d)

    sql_lines << <<~SQL
      UPDATE unit_daily_results SET
        gassan_denom=#{sql_escape(gassan_d)},
        bb_denom=#{sql_escape(bb_d)},
        rb_denom=#{sql_escape(rb_d)},
        est_koyaku_denom=#{sql_escape(koyaku_d)},
        is_high_est=#{is_high},
        is_hidden_v=#{is_hidden_v},
        is_trap_fake=#{is_trap}
      WHERE date=#{sql_escape(r['date'])} AND machine_name=#{sql_escape(r['machine_name'])} AND unit_no=#{r['unit_no'].to_i};
    SQL
    updated += 1
  end
  sql_lines << "COMMIT;"
  run_sql(sql_lines.join("\n"))
  stats = run_sql("SELECT COUNT(*), SUM(is_high_est), SUM(is_hidden_v), SUM(is_trap_fake) FROM unit_daily_results WHERE date >= '#{ERA_START}';").strip.split("|")
  assignments, unmapped = build_model_audit(seen_machines)
  puts JSON.pretty_generate({
    status: "reclassified",
    updated_rows: updated,
    era_rows: stats[0].to_i,
    era_high_est: stats[1].to_i,
    era_hidden_v: stats[2].to_i,
    era_trap_fake: stats[3].to_i,
    model_assignments: assignments,
    unmapped_machines: unmapped
  })
  exit 0
end

INPUT_PATH = ARGV[0] || File.join(DATA_DIR, "unit_data_input.json")

unless File.exist?(INPUT_PATH)
  puts JSON.pretty_generate({ status: "no_input_file", path: INPUT_PATH })
  exit 0
end

raw = JSON.parse(File.read(INPUT_PATH, encoding: "UTF-8"))
machines = raw.is_a?(Hash) ? (raw["machines"] || []) : []
rows = raw.is_a?(Array) ? raw : (raw["rows"] || [])
fetched_at = Time.now.strftime("%Y-%m-%d %H:%M:%S")

sql_lines = ["BEGIN TRANSACTION;"]
imported = 0
seen_machines = []

rows.each do |r|
  if r.is_a?(Array)
    date, m_idx, unit, diff, games, rate_s, bb, rb, gassan_s, bb_s, rb_s = r
    raw_machine = m_idx.is_a?(Integer) ? machines[m_idx] : m_idx.to_s
  else
    date = r["date"]
    raw_machine = r["machine"] || r["machine_name"]
    unit = r["unit"] || r["unit_no"]
    diff = r["diff"] || r["diff_medals"]
    games = r["games"]
    rate_s = r["rate"] || r["payout_rate"]
    bb = r["bb"]
    rb = r["rb"]
    gassan_s = r["gassan"]
    bb_s = r["bb_rate"]
    rb_s = r["rb_rate"]
  end

  machine = MachineHelper.normalize_machine_name(raw_machine)
  next if date.to_s.empty? || machine.empty? || unit.nil?
  seen_machines << machine

  unit_i = unit.to_s.gsub(/[,\s]/, "").to_i
  diff_i = diff.to_s.gsub(/[,\s+＋]/, "").to_i
  games_i = games.to_s.gsub(/[,\s]/, "").to_i
  bb_i = bb.to_s.gsub(/[,\s]/, "").to_i
  rb_i = rb.to_s.gsub(/[,\s]/, "").to_i
  rate_f = parse_rate(rate_s)
  gassan_d = parse_denom(gassan_s) || ((bb_i + rb_i) > 0 && games_i > 0 ? (games_i.to_f / (bb_i + rb_i)).round(1) : nil)
  bb_d = parse_denom(bb_s) || (bb_i > 0 && games_i > 0 ? (games_i.to_f / bb_i).round(1) : nil)
  rb_d = parse_denom(rb_s) || (rb_i > 0 && games_i > 0 ? (games_i.to_f / rb_i).round(1) : nil)
  is_win = diff_i > 0 ? 1 : 0
  koyaku_d = calc_est_koyaku(machine, diff_i, games_i, bb_i, rb_i)
  is_high, is_hidden_v, is_trap = classify_signals(machine, diff_i, games_i, gassan_d, rb_d, koyaku_d)

  sql_lines << <<~SQL
    INSERT INTO unit_daily_results (
      date, machine_name, unit_no, diff_medals, games, payout_rate, bb, rb,
      gassan_str, gassan_denom, bb_denom, rb_denom, is_win, is_high_est,
      est_koyaku_denom, is_hidden_v, is_trap_fake, fetched_at
    ) VALUES (
      #{sql_escape(date)}, #{sql_escape(machine)}, #{unit_i}, #{diff_i}, #{games_i},
      #{sql_escape(rate_f)}, #{bb_i}, #{rb_i}, #{sql_escape(gassan_s.to_s)},
      #{sql_escape(gassan_d)}, #{sql_escape(bb_d)}, #{sql_escape(rb_d)},
      #{is_win}, #{is_high}, #{sql_escape(koyaku_d)}, #{is_hidden_v}, #{is_trap}, #{sql_escape(fetched_at)}
    )
    ON CONFLICT(date, machine_name, unit_no) DO UPDATE SET
      diff_medals=excluded.diff_medals,
      games=excluded.games,
      payout_rate=excluded.payout_rate,
      bb=excluded.bb,
      rb=excluded.rb,
      gassan_str=excluded.gassan_str,
      gassan_denom=excluded.gassan_denom,
      bb_denom=excluded.bb_denom,
      rb_denom=excluded.rb_denom,
      is_win=excluded.is_win,
      is_high_est=excluded.is_high_est,
      est_koyaku_denom=excluded.est_koyaku_denom,
      is_hidden_v=excluded.is_hidden_v,
      is_trap_fake=excluded.is_trap_fake,
      fetched_at=excluded.fetched_at;
  SQL
  imported += 1
end

sql_lines << "COMMIT;"
run_sql(sql_lines.join("\n"))

stats = run_sql("SELECT COUNT(*), COUNT(DISTINCT date), SUM(is_hidden_v), SUM(is_trap_fake) FROM unit_daily_results;").strip.split("|")
assignments, unmapped = build_model_audit(seen_machines)

puts JSON.pretty_generate({
  status: "ok",
  imported_rows: imported,
  db_total_unit_rows: stats[0].to_i,
  db_distinct_dates: stats[1].to_i,
  detected_hidden_v_events: stats[2].to_i,
  detected_fake_traps: stats[3].to_i,
  model_assignments: assignments,
  unmapped_machines: unmapped
})
