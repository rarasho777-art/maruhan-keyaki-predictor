#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "date"
require "cgi"
require "fileutils"
require "open3"
require_relative "machine_helper"

ROOT = File.expand_path("..", __dir__)
DATA_DIR = File.join(ROOT, "data")
DB_PATH = File.join(DATA_DIR, "history.sqlite3")
HTML_PATH = ARGV[0] || File.join(DATA_DIR, "minrepo_latest.html")

FileUtils.mkdir_p(DATA_DIR)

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

def init_db
  run_sql(<<~SQL)
    CREATE TABLE IF NOT EXISTS daily_results (
      date TEXT PRIMARY KEY,
      dow TEXT,
      total_diff INTEGER,
      avg_diff INTEGER,
      avg_games INTEGER,
      raw_picks TEXT,
      report_url TEXT,
      fetched_at TEXT
    );
    CREATE TABLE IF NOT EXISTS daily_picks (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      date TEXT NOT NULL,
      machine_name TEXT NOT NULL,
      tier TEXT NOT NULL,
      tier_weight INTEGER NOT NULL,
      is_matsu INTEGER NOT NULL DEFAULT 0,
      matsu_digit INTEGER,
      UNIQUE(date, machine_name, tier)
    );
    CREATE TABLE IF NOT EXISTS x_posts (
      post_id TEXT PRIMARY KEY,
      posted_at TEXT,
      author_name TEXT,
      is_urajima INTEGER NOT NULL DEFAULT 0,
      content TEXT NOT NULL,
      extracted_hints TEXT,
      post_url TEXT,
      fetched_at TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_picks_date ON daily_picks(date);
    CREATE INDEX IF NOT EXISTS idx_picks_machine ON daily_picks(machine_name);
  SQL
end

def normalize_name(name)
  MachineHelper.normalize_machine_name(name)
end

def parse_int(str)
  s = str.to_s.gsub(/[,\s+＋]/, "")
  return nil if s.empty? || s == "-" || s == "－" || s == "−"
  s.to_i
end

def parse_picks(raw)
  return [] if raw.nil? || raw.strip.empty?
  # Items are prefixed by ☆, ◎, ◯ (or ○), ▲ (or △)
  tokens = raw.scan(/([☆◎◯○▲△])\s*([^☆◎◯○▲△]+)/)
  tokens.map do |sym, label|
    tier = case sym
           when "○" then "◯"
           when "△" then "▲"
           else sym
           end
    weight = case tier
             when "☆" then 3
             when "◎" then 3
             when "◯" then 2
             else 1
             end
    clean = normalize_name(label)
    next if clean.empty?
    if clean =~ /\A末尾(\d)\z/
      { machine_name: clean, tier: tier, tier_weight: weight, is_matsu: 1, matsu_digit: Regexp.last_match(1).to_i }
    else
      { machine_name: clean, tier: tier, tier_weight: weight, is_matsu: 0, matsu_digit: nil }
    end
  end.compact
end

unless File.exist?(HTML_PATH)
  warn "HTML file not found: #{HTML_PATH}"
  exit 1
end

html = File.read(HTML_PATH, encoding: "UTF-8")
init_db

tables = html.scan(/<table[^>]*>.*?<\/table>/m)
data_tables = tables.select { |t| t.include?("総差枚") && t.include?("平均差枚") }

if data_tables.empty?
  warn "No daily data tables found in #{HTML_PATH}"
  exit 1
end

today = Date.today
current_year = today.year
prev_month = nil
fetched_at = Time.now.strftime("%Y-%m-%d %H:%M:%S")
records = []

data_tables.each do |tbl|
  rows = tbl.scan(/<tr[^>]*>.*?<\/tr>/m)
  rows.each do |row|
    cells = row.scan(/<t[hd][^>]*>(.*?)<\/t[hd]>/m).map do |c|
      CGI.unescapeHTML(c[0].gsub(/<[^>]+>/, " ").gsub(/\s+/, " ").strip)
    end
    next if cells.size < 4
    date_cell = cells[0]
    if date_cell =~ /\A(\d{4})\/(\d{1,2})\/(\d{1,2})\((.)\)\z/
      year = Regexp.last_match(1).to_i
      month = Regexp.last_match(2).to_i
      day = Regexp.last_match(3).to_i
      dow = Regexp.last_match(4)
      current_year = year
      prev_month = month
    elsif date_cell =~ /\A(\d{1,2})\/(\d{1,2})\((.)\)\z/
      month = Regexp.last_match(1).to_i
      day = Regexp.last_match(2).to_i
      dow = Regexp.last_match(3)

      if prev_month.nil?
        current_year -= 1 if month > today.month + 1
      elsif month > prev_month
        current_year -= 1
      end
      prev_month = month
      year = current_year
    else
      next
    end

    begin
      date_str = Date.new(year, month, day).strftime("%Y-%m-%d")
    rescue ArgumentError
      next
    end

    total_diff = parse_int(cells[1])
    avg_diff = parse_int(cells[2])
    avg_games = parse_int(cells[3])
    raw_picks = cells[4].to_s.strip
    report_url = row[/href="(https:\/\/min-repo\.com\/\d+\/)"/, 1] || ""

    records << {
      date: date_str,
      dow: dow,
      total_diff: total_diff,
      avg_diff: avg_diff,
      avg_games: avg_games,
      raw_picks: raw_picks,
      report_url: report_url,
      picks: parse_picks(raw_picks)
    }
  end
end

sql_lines = ["BEGIN TRANSACTION;"]
records.each do |r|
  sql_lines << <<~SQL
    INSERT INTO daily_results (date, dow, total_diff, avg_diff, avg_games, raw_picks, report_url, fetched_at)
    VALUES (#{sql_escape(r[:date])}, #{sql_escape(r[:dow])}, #{sql_escape(r[:total_diff])}, #{sql_escape(r[:avg_diff])}, #{sql_escape(r[:avg_games])}, #{sql_escape(r[:raw_picks])}, #{sql_escape(r[:report_url])}, #{sql_escape(fetched_at)})
    ON CONFLICT(date) DO UPDATE SET
      dow=excluded.dow,
      total_diff=excluded.total_diff,
      avg_diff=excluded.avg_diff,
      avg_games=excluded.avg_games,
      raw_picks=excluded.raw_picks,
      report_url=excluded.report_url,
      fetched_at=excluded.fetched_at;
    DELETE FROM daily_picks WHERE date = #{sql_escape(r[:date])};
  SQL

  r[:picks].each do |p|
    sql_lines << <<~SQL
      INSERT OR IGNORE INTO daily_picks (date, machine_name, tier, tier_weight, is_matsu, matsu_digit)
      VALUES (#{sql_escape(r[:date])}, #{sql_escape(p[:machine_name])}, #{sql_escape(p[:tier])}, #{p[:tier_weight]}, #{p[:is_matsu]}, #{sql_escape(p[:matsu_digit])});
    SQL
  end
end
sql_lines << "COMMIT;"

run_sql(sql_lines.join("\n"))

total_days = run_sql("SELECT COUNT(*) FROM daily_results;").strip
latest_date = run_sql("SELECT MAX(date) FROM daily_results;").strip
oldest_date = run_sql("SELECT MIN(date) FROM daily_results;").strip
total_picks = run_sql("SELECT COUNT(*) FROM daily_picks;").strip

puts JSON.pretty_generate({
  parsed_rows: records.size,
  db_total_days: total_days.to_i,
  db_total_picks: total_picks.to_i,
  oldest_date: oldest_date,
  latest_date: latest_date
})
