#!/usr/bin/env ruby
# frozen_string_literal: true

# Lightweight HTTP fallback fetcher for min-repo.com (Maruhan Mito Keyakidai).
# Dynamically discovers all machines matching config.json focus_machine_patterns
# ("ハナハナ" / "ジャグラー") on each daily report page — no hardcoded machine list!

require "net/http"
require "uri"
require "cgi"
require "json"
require "date"
require "open3"
require "fileutils"
require_relative "machine_helper"

ROOT = File.expand_path("..", __dir__)
DATA_DIR = File.join(ROOT, "data")
DB_PATH = File.join(DATA_DIR, "history.sqlite3")
LINE_TXT = File.join(DATA_DIR, "line_history.txt")
CONFIG = JSON.parse(File.read(File.join(ROOT, "config.json"), encoding: "UTF-8"))
MINREPO_TAG_URL = CONFIG["minrepo_tag_url"]
ERA_START = CONFIG["era_start_date"] || "2026-09-01"
STORE_NAME = CONFIG["store_name"] || "マルハン水戸けやき台店"
MAX_DAYS = (ENV["FETCH_MAX_DAYS"] || "3").to_i
DOW_JP = %w[日 月 火 水 木 金 土].freeze

def append_line_input_if_present
  raw = ENV["LINE_TEXT_INPUT"].to_s.strip
  return if raw.empty?

  FileUtils.mkdir_p(DATA_DIR)
  entry =
    if raw =~ /\A\d{4}[\/\-\.]\d{1,2}[\/\-\.]\d{1,2}/
      "\n#{raw}\n"
    else
      now = Time.now
      dow = DOW_JP[now.wday]
      date_hdr = now.strftime("%Y/%m/%d") + "(#{dow})"
      time_str = now.strftime("%H:%M")
      escaped = raw.gsub('"', '""')
      "\n#{date_hdr}\n#{time_str}\t#{STORE_NAME}\t\"#{escaped}\"\n"
    end

  File.open(LINE_TXT, "a", encoding: "UTF-8") { |f| f.write(entry) }
  puts "[cloud_fetch] Appended smartphone LINE input to #{LINE_TXT} (#{raw.length} chars)."
end

def http_get(url_str, max_redirects: 5, retries: 2)
  attempt = 0
  loop do
    attempt += 1
    current = url_str
    redirects = 0
    begin
      loop do
        uri = URI.parse(current)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = (uri.scheme == "https")
        http.open_timeout = 15
        http.read_timeout = 25
        req = Net::HTTP::Get.new(uri.request_uri)
        req["User-Agent"] = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
        req["Accept-Language"] = "ja,en-US;q=0.9,en;q=0.8"
        res = http.request(req)

        if res.is_a?(Net::HTTPRedirection) && res["location"] && redirects < max_redirects
          current = URI.join(current, res["location"]).to_s
          redirects += 1
          next
        end

        code = res.code.to_i
        if code == 200
          body = res.body.to_s
          body.force_encoding("UTF-8")
          body = body.encode("UTF-8", invalid: :replace, undef: :replace)
          return [code, body]
        elsif [500, 502, 503, 504, 429].include?(code) && attempt <= retries
          warn "[cloud_fetch] HTTP #{code} on #{url_str} (attempt #{attempt}/#{retries + 1}), retrying in 5s..."
          sleep 5
          break
        else
          return [code, res.body.to_s]
        end
      end
    rescue StandardError => e
      if attempt <= retries
        warn "[cloud_fetch] Error fetching #{url_str}: #{e.message} (retrying...)"
        sleep 5
      else
        return [0, e.message]
      end
    end
  end
end

def query_json(sql)
  return [] unless File.exist?(DB_PATH)
  stdout, stderr, status = Open3.capture3("sqlite3", "-json", DB_PATH, sql)
  unless status.success?
    warn "SQLite error: #{stderr}"
    return []
  end
  return [] if stdout.strip.empty?
  JSON.parse(stdout)
end

def extract_focus_kishu_links(report_html, base_url)
  links = []
  seen = {}
  report_html.scan(/<a\b[^>]*href="([^"]*kishu=[^"]*)"[^>]*>(.*?)<\/a>/im).each do |raw_href, inner|
    href_unesc = CGI.unescapeHTML(raw_href.to_s)
    full_url = URI.join(base_url, href_unesc).to_s
    q_match = href_unesc[/[?&]kishu=([^&#]+)/, 1]
    decoded_q = q_match ? CGI.unescape(q_match) : ""
    label = CGI.unescapeHTML(inner.to_s.gsub(/<[^>]+>/, " ").gsub(/\s+/, " ").strip)
    raw_name = decoded_q.empty? ? label : decoded_q
    norm_name = MachineHelper.normalize_machine_name(raw_name)
    next unless MachineHelper.focus_machine?(norm_name, CONFIG)
    next if seen[norm_name]
    seen[norm_name] = true
    links << { raw_name: raw_name, norm_name: norm_name, url: full_url }
  end
  links
end

def parse_unit_table(html, date_str, machine_name)
  tables = html.scan(/<table[^>]*>.*?<\/table>/m)
  unit_tbl = tables.find { |t| t.include?("台番") && t.include?("差枚") && t.include?("G数") }
  return [] unless unit_tbl

  rows = unit_tbl.scan(/<tr[^>]*>.*?<\/tr>/m)
  return [] if rows.size < 2

  headers = rows.first.scan(/<t[hd][^>]*>(.*?)<\/t[hd]>/m).map do |c|
    CGI.unescapeHTML(c[0].gsub(/<[^>]+>/, " ").gsub(/\s+/, " ").strip)
  end

  idx_unit = headers.index { |h| h.include?("台番") } || 0
  idx_diff = headers.index { |h| h.include?("差枚") } || 1
  idx_games = headers.index { |h| h.include?("G数") } || 2
  idx_rate = headers.index { |h| h.include?("出率") }
  idx_bb = headers.index { |h| h == "BB" } || headers.index { |h| h.include?("BB") && !h.include?("確率") }
  idx_rb = headers.index { |h| h == "RB" } || headers.index { |h| h.include?("RB") && !h.include?("確率") }
  idx_gassan = headers.index { |h| h.include?("合成") || h.include?("合算") }
  idx_bb_rate = headers.index { |h| h.include?("BB確率") }
  idx_rb_rate = headers.index { |h| h.include?("RB確率") }

  out = []
  rows[1..-1].each do |tr|
    cells = tr.scan(/<t[hd][^>]*>(.*?)<\/t[hd]>/m).map do |c|
      CGI.unescapeHTML(c[0].gsub(/<[^>]+>/, " ").gsub(/\s+/, " ").strip)
    end
    next if cells.size <= [idx_unit, idx_diff, idx_games].max

    unit_s = cells[idx_unit].to_s.gsub(/[,\s]/, "")
    next unless unit_s =~ /\A\d+\z/

    unit_i = unit_s.to_i
    next if unit_i <= 0

    out << {
      date: date_str,
      machine: machine_name,
      unit: unit_i,
      diff: cells[idx_diff].to_s,
      games: cells[idx_games].to_s,
      rate: idx_rate ? cells[idx_rate].to_s : "-",
      bb: idx_bb ? cells[idx_bb].to_s : "0",
      rb: idx_rb ? cells[idx_rb].to_s : "0",
      gassan: idx_gassan ? cells[idx_gassan].to_s : "-",
      bb_rate: idx_bb_rate ? cells[idx_bb_rate].to_s : "-",
      rb_rate: idx_rb_rate ? cells[idx_rb_rate].to_s : "-"
    }
  end
  out
end

append_line_input_if_present
FileUtils.mkdir_p(DATA_DIR)

puts "[cloud_fetch] Fetching min-repo tag page (#{STORE_NAME})..."
code, tag_html = http_get(MINREPO_TAG_URL)
if code == 200 && tag_html.include?("総差枚")
  html_path = File.join(DATA_DIR, "minrepo_latest.html")
  File.write(html_path, tag_html)
  out, err, st = Open3.capture3("ruby", File.join(ROOT, "scripts", "fetch_minrepo.rb"), html_path)
  puts out unless out.empty?
  warn err unless err.empty? || st.success?
else
  warn "[cloud_fetch] Failed to fetch tag page (HTTP #{code}); continuing with existing DB."
end

# Ensure unit_daily_results table exists before querying
Open3.capture3("ruby", File.join(ROOT, "scripts", "import_units.rb"), File.join(DATA_DIR, "__nonexistent__.json"))

recent_days = query_json(<<~SQL)
  SELECT date, report_url
  FROM daily_results
  WHERE date >= '#{ERA_START}' AND report_url IS NOT NULL AND report_url != ''
  ORDER BY date DESC
  LIMIT #{MAX_DAYS};
SQL

existing_counts = Hash.new(0)
query_json("SELECT date, machine_name, COUNT(*) AS cnt FROM unit_daily_results WHERE date >= '#{ERA_START}' GROUP BY date, machine_name;").each do |r|
  existing_counts[[r["date"], r["machine_name"]]] = r["cnt"].to_i
end

collected_rows = []
delay_sec = (ENV["FETCH_DELAY_SEC"] || "2.5").to_f

recent_days.each do |day|
  d_str = day["date"]
  base_url = day["report_url"].to_s.strip
  next if base_url.empty?

  sleep delay_sec
  puts "[cloud_fetch] Visiting report page #{d_str}: #{base_url}"
  r_code, rep_html = http_get(base_url)
  unless r_code == 200
    warn "[cloud_fetch] HTTP #{r_code} on report page #{base_url}; skipping."
    next
  end

  focus_links = extract_focus_kishu_links(rep_html, base_url)
  puts "[cloud_fetch] #{d_str}: discovered #{focus_links.size} focus machines (#{focus_links.map { |l| l[:norm_name] }.join(', ')})"

  focus_links.each do |lk|
    if existing_counts[[d_str, lk[:norm_name]]] >= 1
      puts "[cloud_fetch] #{d_str} / #{lk[:norm_name]}: already in DB (#{existing_counts[[d_str, lk[:norm_name]]]} units), skipping."
      next
    end

    sleep delay_sec
    puts "[cloud_fetch] Fetching #{d_str} / #{lk[:norm_name]} ..."
    m_code, m_html = http_get(lk[:url])
    if m_code == 200
      parsed = parse_unit_table(m_html, d_str, lk[:norm_name])
      if parsed.empty?
        warn "[cloud_fetch] No unit table found on #{lk[:url]}"
      else
        puts "[cloud_fetch] Parsed #{parsed.size} units for #{d_str} / #{lk[:norm_name]}"
        collected_rows.concat(parsed)
      end
    else
      warn "[cloud_fetch] HTTP #{m_code} on #{d_str} / #{lk[:norm_name]} (skipping gracefully)"
    end
  end
end

if collected_rows.empty?
  puts "[cloud_fetch] No new per-unit rows fetched (already up to date or source unavailable)."
else
  input_path = File.join(DATA_DIR, "unit_data_input.json")
  File.write(input_path, JSON.pretty_generate({ rows: collected_rows }))
  out, err, st = Open3.capture3("ruby", File.join(ROOT, "scripts", "import_units.rb"), input_path)
  puts out unless out.empty?
  warn err unless err.empty? || st.success?
end
