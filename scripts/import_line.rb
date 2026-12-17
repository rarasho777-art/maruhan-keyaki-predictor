#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "open3"
require "digest"
require "date"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
DATA_DIR = File.join(ROOT, "data")
DB_PATH = File.join(DATA_DIR, "history.sqlite3")
CONFIG = JSON.parse(File.read(File.join(ROOT, "config.json"), encoding: "UTF-8"))
ERA_START = CONFIG["era_start_date"] || "2026-09-01"
STORE_ALIASES = Array(CONFIG["store_aliases"]).reject(&:empty?)
STORE_ALIASES << CONFIG["store_name"] if STORE_ALIASES.empty?
LINE_TXT = ARGV[0] || File.join(DATA_DIR, "line_history.txt")

FileUtils.mkdir_p(DATA_DIR)

def sanitize_utf8(val)
  val.to_s.encode("UTF-8", invalid: :replace, undef: :replace, replace: "").delete("\0")
end

def sql_escape(val)
  return "NULL" if val.nil?
  return val.to_s if val.is_a?(Integer) || val.is_a?(Float)
  s = sanitize_utf8(val).gsub("\r\n", "\n").gsub("\r", "\n")
  return "''" if s.empty?
  s.split("\n", -1).map { |line| "'#{line.gsub("'", "''")}'" }.join(" || char(10) || ")
end

def run_sql(sql)
  stdout, stderr, status = Open3.capture3("sqlite3", DB_PATH, stdin_data: sql)
  unless status.success?
    warn "SQLite error: #{stderr}"
    exit 1
  end
  stdout
end

run_sql(<<~SQL)
  CREATE TABLE IF NOT EXISTS line_messages (
    msg_id TEXT PRIMARY KEY,
    sent_date TEXT NOT NULL,
    sent_time TEXT,
    target_date TEXT,
    is_morning INTEGER NOT NULL DEFAULT 0,
    sender TEXT,
    content TEXT NOT NULL,
    extracted_hints TEXT,
    fetched_at TEXT
  );
  CREATE INDEX IF NOT EXISTS idx_line_date ON line_messages(sent_date);
SQL

existing_cols = run_sql("PRAGMA table_info(line_messages);").lines.map { |l| l.split("|")[1].to_s.strip }
{
  "target_date" => "TEXT",
  "is_morning" => "INTEGER NOT NULL DEFAULT 0"
}.each do |col, col_type|
  next if existing_cols.include?(col)
  run_sql("ALTER TABLE line_messages ADD COLUMN #{col} #{col_type};")
end
run_sql("CREATE INDEX IF NOT EXISTS idx_line_target_date ON line_messages(target_date);")

unless File.exist?(LINE_TXT)
  puts JSON.pretty_generate({ status: "no_line_file", path: LINE_TXT })
  exit 0
end

HINT_KW = {
  "ハナハナ" => %w[ハナハナ ニューキング ニューキン キングハナハナ キンハナ ドラゴンハナハナ ドラハナ スターハナハナ スタハナ ハイビスカス 🌺],
  "ジャグラー" => %w[ジャグラー ジャグラ― マイジャグ マイジャグラー ゴージャグ ハッピー ファンキー ガールズ アイム ペカ 🤡],
  "スマスロ・その他" => %w[円島 沖ドキ 東京喰種 戦国乙女 炎炎 モンキー 北斗 カバネリ ノーマル ボーナストリガー],
  "イベント・仕掛け" => %w[全身全霊 周年 周年月間 新台入替 大型設備変更 増台 配置変更 オンライン抽選 抽選時間 充電完了 白軍手 ﾄﾞｽｺｲ オススメ 感謝]
}.freeze

AUTO_REPLY_PATTERNS = [
  /\A\[写真\]\z/,
  /\A\[スタンプ\]\z/,
  /\A\d+月営業案内\z/
].freeze

def extract_line_hints(text)
  found = {}
  HINT_KW.each do |k, words|
    m = words.select { |w| text.downcase.include?(w.downcase) }
    found[k] = m unless m.empty?
  end
  found
end

def store_sender?(sender)
  s = sender.to_s.strip
  return true if STORE_ALIASES.any? { |a| s.include?(a) }
  s.include?("マルハン") || s.include?("けやき")
end

raw_text = sanitize_utf8(File.read(LINE_TXT, encoding: "UTF-8")).sub(/\A\uFEFF/, "").gsub("\r\n", "\n").gsub("\r", "\n")
lines = raw_text.lines
current_date = nil
messages = []
cur_msg = nil
in_quoted_msg = false

lines.each do |raw_line|
  line = raw_line.chomp
  next if !in_quoted_msg && cur_msg.nil? && line.strip.start_with?("#")
  if !in_quoted_msg && line =~ /\A(\d{4})[\/\-\.](\d{1,2})[\/\-\.](\d{1,2})(?:\([^)]*\)|\s+[月火水木金土日])?\s*\z/
    y = Regexp.last_match(1).to_i
    mo = Regexp.last_match(2).to_i
    da = Regexp.last_match(3).to_i
    if Date.valid_date?(y, mo, da)
      messages << cur_msg if cur_msg
      cur_msg = nil
      current_date = format("%04d-%02d-%02d", y, mo, da)
    elsif cur_msg
      cur_msg[:content] = "#{cur_msg[:content]}\n#{line}"
    end
  elsif !in_quoted_msg && current_date && line =~ /\A(\d{1,2}:\d{2})\t([^\t]+)\t(.*)\z/
    m_time = Regexp.last_match(1)
    m_sender = Regexp.last_match(2).strip
    raw_body = Regexp.last_match(3)
    messages << cur_msg if cur_msg
    starts_q = raw_body.start_with?('"')
    ends_q = starts_q && raw_body.length >= 2 && raw_body.end_with?('"') && !raw_body.end_with?('""')
    in_quoted_msg = starts_q && !ends_q
    cleaned_body = starts_q ? raw_body.sub(/\A"/, "") : raw_body
    cleaned_body = cleaned_body.sub(/"\z/, "") if ends_q
    cur_msg = {
      date: current_date,
      time: m_time,
      sender: m_sender,
      content: cleaned_body.gsub('""', '"')
    }
  elsif cur_msg
    if in_quoted_msg
      trailing_quotes = line[/\"+\z/].to_s.length
      if trailing_quotes.odd?
        in_quoted_msg = false
        part = line.sub(/"\z/, "").gsub('""', '"')
      else
        part = line.gsub('""', '"')
      end
      cur_msg[:content] = "#{cur_msg[:content]}\n#{part}" unless part.empty?
    elsif !line.strip.empty?
      cur_msg[:content] = "#{cur_msg[:content]}\n#{line.gsub(/"\z/, '').gsub('""', '"')}"
    end
  end
end
messages << cur_msg if cur_msg

fetched_at = Time.now.strftime("%Y-%m-%d %H:%M:%S")
sql_lines = ["BEGIN TRANSACTION;", "DELETE FROM line_messages;"]
imported = 0
seen_ids = {}

messages.each do |m|
  next unless store_sender?(m[:sender])
  content = m[:content].strip
  next if content.empty?
  next if AUTO_REPLY_PATTERNS.any? { |re| content.match?(re) }

  hr = m[:time].to_s.split(":")[0].to_i
  is_morning = hr < 12 ? 1 : 0
  target_date = begin
                  is_morning == 1 ? m[:date] : (Date.parse(m[:date]) + 1).strftime("%Y-%m-%d")
                rescue ArgumentError
                  m[:date]
                end

  msg_id = Digest::SHA256.hexdigest("#{m[:date]}|#{m[:time]}|#{content}")[0, 16]
  next if seen_ids[msg_id]
  seen_ids[msg_id] = true

  hints = extract_line_hints(content)
  sql_lines << <<~SQL
    INSERT INTO line_messages (msg_id, sent_date, sent_time, target_date, is_morning, sender, content, extracted_hints, fetched_at)
    VALUES (
      #{sql_escape(msg_id)}, #{sql_escape(m[:date])}, #{sql_escape(m[:time])},
      #{sql_escape(target_date)}, #{is_morning}, #{sql_escape(m[:sender])},
      #{sql_escape(content)}, #{sql_escape(JSON.generate(hints))}, #{sql_escape(fetched_at)}
    );
  SQL
  imported += 1
end

sql_lines << "COMMIT;"
run_sql(sql_lines.join("\n"))

total_era = run_sql("SELECT COUNT(*), COUNT(DISTINCT target_date), MIN(sent_date), MAX(sent_date) FROM line_messages WHERE sent_date >= '#{ERA_START}';").strip.split("|")
puts JSON.pretty_generate({
  status: "ok",
  imported_store_messages: imported,
  era_messages: total_era[0].to_i,
  era_target_days: total_era[1].to_i,
  era_oldest_date: total_era[2],
  era_latest_date: total_era[3]
})
