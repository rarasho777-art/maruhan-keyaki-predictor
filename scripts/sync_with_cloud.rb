#!/usr/bin/env ruby
# frozen_string_literal: true

require "net/http"
require "uri"
require "json"
require "base64"
require "fileutils"
require "open3"

REPO = ENV["GITHUB_REPO"] || "rarasho777-art/maruhan-keyaki-predictor"
BRANCH = ENV["GITHUB_BRANCH"] || "main"
ROOT = File.expand_path("..", __dir__)
SHA_FILE = File.join(ROOT, "data", ".cloud_sync_sha")

TOKEN_CANDIDATES = [
  ENV["GH_PAT"],
  ENV["GITHUB_TOKEN"],
  File.expand_path("~/.config/maruhan-keyaki/gh_token")
].freeze

SYNC_FILES = %w[
  data/history.sqlite3
  data/line_history.txt
  data/closed_days.json
  data/user_notes.txt
  data/latest_analysis.json
  data/latest_day_expectation.json
  data/latest_unit_analysis.json
  data/history_archive.json
  web/index.html
  web/history.html
  web/ai_context.json
].freeze

CODE_SYNC_FILES = %w[
  .gitignore
  README.md
  config.json
  data/custom_rules.json
  .github/workflows/daily-predict.yml
  web/_headers
  lib/ai-advisor.ts
  functions/_middleware.ts
  functions/api/discuss.ts
  functions/api/trigger-update.ts
  functions/api/update-status.ts
  functions/api/line-webhook.ts
  scripts/machine_helper.rb
  scripts/fetch_minrepo.rb
  scripts/x_hints.rb
  scripts/import_line.rb
  scripts/import_units.rb
  scripts/analyze_predict.rb
  scripts/day_expectation.rb
  scripts/unit_learn_predict.rb
  scripts/build_dashboard.rb
  scripts/build_history_page.rb
  scripts/prepare_sheets_batch.rb
  scripts/cloud_fetch_minrepo.mjs
  scripts/cloud_fetch_minrepo.rb
  scripts/sync_with_cloud.rb
  scripts/sync_sheets_from_cloud.sh
  scripts/run_daily.sh
  scripts/serve_dashboard.rb
].freeze

def load_token
  TOKEN_CANDIDATES.each do |cand|
    next if cand.nil? || cand.empty?
    if File.file?(cand)
      val = File.read(cand).strip
      return val unless val.empty?
    elsif !cand.include?("/")
      return cand.strip unless cand.strip.empty?
    end
  end
  nil
end

def gh_req(token, method, path, body = nil)
  uri = URI.parse("https://api.github.com#{path}")
  http = Net::HTTP.new(uri.host, uri.port)
  http.use_ssl = true
  http.open_timeout = 15
  http.read_timeout = 60
  klass = case method
          when :get then Net::HTTP::Get
          when :post then Net::HTTP::Post
          when :put then Net::HTTP::Put
          when :patch then Net::HTTP::Patch
          else raise "Unsupported method #{method}"
          end
  req = klass.new(uri.request_uri)
  req["Authorization"] = "Bearer #{token}"
  req["Accept"] = "application/vnd.github+json"
  req["X-GitHub-Api-Version"] = "2022-11-28"
  req["User-Agent"] = "maruhan-keyaki-sync"
  if body
    req["Content-Type"] = "application/json"
    req.body = JSON.generate(body)
  end
  res = http.request(req)
  parsed = begin
             JSON.parse(res.body.to_s)
           rescue StandardError
             { "raw" => res.body.to_s }
           end
  [res.code.to_i, parsed]
end

def fetch_remote_head_and_tree(token)
  ref_code, ref_info = gh_req(token, :get, "/repos/#{REPO}/git/ref/heads/#{BRANCH}")
  raise "Failed to read ref #{BRANCH}: HTTP #{ref_code} #{ref_info}" unless ref_code == 200
  head_sha = ref_info.dig("object", "sha")

  c_code, commit_info = gh_req(token, :get, "/repos/#{REPO}/git/commits/#{head_sha}")
  raise "Failed to read commit #{head_sha}: HTTP #{c_code}" unless c_code == 200
  tree_sha = commit_info.dig("tree", "sha")

  t_code, tree_info = gh_req(token, :get, "/repos/#{REPO}/git/trees/#{tree_sha}?recursive=1")
  raise "Failed to read tree #{tree_sha}: HTTP #{t_code}" unless t_code == 200

  blobs = {}
  (tree_info["tree"] || []).each do |entry|
    blobs[entry["path"]] = entry["sha"] if entry["type"] == "blob"
  end
  [head_sha, tree_sha, blobs]
end

def download_blob(token, blob_sha)
  b_code, b_res = gh_req(token, :get, "/repos/#{REPO}/git/blobs/#{blob_sha}")
  raise "Failed to fetch blob #{blob_sha}: HTTP #{b_code}" unless b_code == 200
  Base64.decode64(b_res["content"].to_s)
end

def sqlite_row_counts(db_path)
  sql = <<~SQL
    SELECT 'daily_results', COUNT(*) FROM daily_results
    UNION ALL SELECT 'daily_picks', COUNT(*) FROM daily_picks
    UNION ALL SELECT 'x_posts', COUNT(*) FROM x_posts
    UNION ALL SELECT 'unit_daily_results', COUNT(*) FROM unit_daily_results
    UNION ALL SELECT 'line_messages', COUNT(*) FROM line_messages;
  SQL
  out, err, status = Open3.capture3("sqlite3", db_path, sql)
  raise "sqlite3 count failed: #{err}" unless status.success?
  counts = {}
  out.each_line do |line|
    tbl, cnt = line.strip.split("|", 2)
    counts[tbl] = cnt.to_i if tbl && cnt
  end
  counts
end

def merge_local_into_cloud_db(cloud_db_path, local_db_path)
  return 0 unless File.exist?(local_db_path) && File.size(local_db_path) > 0

  before_counts = sqlite_row_counts(cloud_db_path)
  escaped_local = local_db_path.gsub("'", "''")
  merge_sql = <<~SQL
    PRAGMA busy_timeout = 5000;
    ATTACH DATABASE '#{escaped_local}' AS localdb;
    BEGIN IMMEDIATE;
    INSERT OR IGNORE INTO main.daily_results
      (date, dow, total_diff, avg_diff, avg_games, raw_picks, report_url, fetched_at)
      SELECT date, dow, total_diff, avg_diff, avg_games, raw_picks, report_url, fetched_at
      FROM localdb.daily_results;
    INSERT OR IGNORE INTO main.daily_picks
      (date, machine_name, tier, tier_weight, is_matsu, matsu_digit)
      SELECT date, machine_name, tier, tier_weight, is_matsu, matsu_digit
      FROM localdb.daily_picks;
    INSERT OR IGNORE INTO main.x_posts
      (post_id, posted_at, author_name, is_urajima, content, extracted_hints, post_url, fetched_at)
      SELECT post_id, posted_at, author_name, is_urajima, content, extracted_hints, post_url, fetched_at
      FROM localdb.x_posts;
    INSERT OR IGNORE INTO main.unit_daily_results
      (date, machine_name, unit_no, diff_medals, games, payout_rate, bb, rb, gassan_str, gassan_denom, bb_denom, rb_denom, is_win, is_high_est, fetched_at, est_koyaku_denom, is_hidden_v, is_trap_fake)
      SELECT date, machine_name, unit_no, diff_medals, games, payout_rate, bb, rb, gassan_str, gassan_denom, bb_denom, rb_denom, is_win, is_high_est, fetched_at, est_koyaku_denom, is_hidden_v, is_trap_fake
      FROM localdb.unit_daily_results;
    INSERT OR IGNORE INTO main.line_messages
      (msg_id, sent_date, sent_time, sender, content, extracted_hints, fetched_at, target_date, is_morning)
      SELECT msg_id, sent_date, sent_time, sender, content, extracted_hints, fetched_at, target_date, is_morning
      FROM localdb.line_messages;
    COMMIT;
    DETACH DATABASE localdb;
  SQL
  _out, err, status = Open3.capture3("sqlite3", cloud_db_path, merge_sql)
  raise "sqlite3 merge failed: #{err}" unless status.success?

  after_counts = sqlite_row_counts(cloud_db_path)
  added = 0
  after_counts.each do |tbl, cnt|
    diff = cnt - (before_counts[tbl] || 0)
    if diff > 0
      puts "  [merge] Preserved #{diff} local-only row(s) in #{tbl}"
      added += diff
    end
  end
  added
end

def merge_line_history(cloud_bytes, local_path)
  cloud_txt = cloud_bytes.force_encoding("UTF-8")
  return [cloud_txt, false] unless File.exist?(local_path)

  local_txt = File.read(local_path, encoding: "UTF-8")
  return [cloud_txt, false] if local_txt.strip.empty? || cloud_txt == local_txt
  return [cloud_txt, false] if cloud_txt.include?(local_txt.strip)
  return [local_txt, true] if local_txt.include?(cloud_txt.strip)

  # Both sides appended different text: preserve cloud + any missing lines from local
  cloud_lines = cloud_txt.lines.map(&:rstrip)
  extra_lines = local_txt.lines.map(&:rstrip).reject { |l| l.empty? || cloud_lines.include?(l) }
  return [cloud_txt, false] if extra_lines.empty?

  merged = cloud_txt.rstrip + "\n\n" + extra_lines.join("\n") + "\n"
  [merged, true]
end

def merge_closed_days(cloud_bytes, local_path)
  cloud_json = begin
                 JSON.parse(cloud_bytes.force_encoding("UTF-8"))
               rescue StandardError
                 { "closed_days" => [] }
               end
  cloud_list = Array(cloud_json["closed_days"]).select { |c| c.is_a?(Hash) && c["date"].to_s =~ /\A\d{4}-\d{2}-\d{2}\z/ }
  return [JSON.pretty_generate({ "updated_at" => cloud_json["updated_at"] || Time.now.strftime("%Y-%m-%d %H:%M:%S"), "closed_days" => cloud_list.sort_by { |c| c["date"] } }) + "\n", false] unless File.exist?(local_path)

  local_json = begin
                 JSON.parse(File.read(local_path, encoding: "UTF-8"))
               rescue StandardError
                 { "closed_days" => [] }
               end
  local_list = Array(local_json["closed_days"]).select { |c| c.is_a?(Hash) && c["date"].to_s =~ /\A\d{4}-\d{2}-\d{2}\z/ }

  merged_map = {}
  cloud_list.each { |c| merged_map[c["date"]] = c }
  local_extra = false
  local_list.each do |c|
    d = c["date"]
    if !merged_map.key?(d)
      merged_map[d] = c
      local_extra = true
    elsif c["source"] == "manual" && merged_map[d]["source"] != "manual"
      merged_map[d] = c
      local_extra = true
    end
  end

  merged_payload = {
    "updated_at" => local_extra ? Time.now.strftime("%Y-%m-%d %H:%M:%S") : (cloud_json["updated_at"] || Time.now.strftime("%Y-%m-%d %H:%M:%S")),
    "closed_days" => merged_map.values.sort_by { |c| c["date"] }
  }
  [JSON.pretty_generate(merged_payload) + "\n", local_extra]
end

def rebuild_local_outputs
  target_date = Time.now.strftime("%Y-%m-%d")
  puts "  [rebuild] Recomputing predictions & HTML for #{target_date} after merge..."
  [
    ["ruby", File.join(ROOT, "scripts/import_line.rb"), File.join(ROOT, "data/line_history.txt")],
    ["ruby", File.join(ROOT, "scripts/analyze_predict.rb"), target_date],
    ["ruby", File.join(ROOT, "scripts/day_expectation.rb"), target_date],
    ["ruby", File.join(ROOT, "scripts/unit_learn_predict.rb"), target_date],
    ["ruby", File.join(ROOT, "scripts/build_dashboard.rb")],
    ["ruby", File.join(ROOT, "scripts/build_history_page.rb")],
    ["ruby", File.join(ROOT, "scripts/prepare_sheets_batch.rb")]
  ].each do |cmd|
    out, err, status = Open3.capture3(*cmd)
    unless status.success?
      raise "Rebuild failed at #{cmd.join(' ')}: #{err}\n#{out}"
    end
  end
end

def atomic_write(path, bytes)
  FileUtils.mkdir_p(File.dirname(path))
  tmp = "#{path}.tmp.#{Process.pid}"
  File.binwrite(tmp, bytes)
  File.rename(tmp, path)
end

def do_pull(token, force: false, skip_rebuild: false)
  head_sha, _tree_sha, blobs = fetch_remote_head_and_tree(token)
  local_sha = File.exist?(SHA_FILE) ? File.read(SHA_FILE).strip : ""

  if !force && local_sha == head_sha
    puts "[cloud-sync] Already up to date with #{REPO}@#{BRANCH} (#{head_sha[0, 8]})"
    return { updated: false, merged_local: false, head_sha: head_sha }
  end

  puts "[cloud-sync] Pulling latest from #{REPO}@#{BRANCH} (#{local_sha[0, 8]} -> #{head_sha[0, 8]})..."

  local_only_rows = 0
  local_line_extra = false
  local_closed_extra = false

  # 1. SQLite DB smart merge
  if (db_sha = blobs["data/history.sqlite3"])
    cloud_db_bytes = download_blob(token, db_sha)
    local_db_path = File.join(ROOT, "data/history.sqlite3")
    tmp_db_path = File.join(ROOT, "data/.cloud_history.sqlite3.tmp")
    File.binwrite(tmp_db_path, cloud_db_bytes)
    begin
      local_only_rows = merge_local_into_cloud_db(tmp_db_path, local_db_path)
      File.rename(tmp_db_path, local_db_path)
      puts "  <- data/history.sqlite3 (#{File.size(local_db_path)} bytes, local_only_preserved=#{local_only_rows})"
    ensure
      File.delete(tmp_db_path) if File.exist?(tmp_db_path)
    end
  end

  # 2. LINE history lossless merge
  if (line_sha = blobs["data/line_history.txt"])
    cloud_line_bytes = download_blob(token, line_sha)
    local_line_path = File.join(ROOT, "data/line_history.txt")
    merged_txt, local_line_extra = merge_line_history(cloud_line_bytes, local_line_path)
    atomic_write(local_line_path, merged_txt.b)
    puts "  <- data/line_history.txt (#{merged_txt.bytesize} bytes, local_extra=#{local_line_extra})"
  end

  # 2b. Closed days JSON lossless merge
  if (cd_sha = blobs["data/closed_days.json"])
    cloud_cd_bytes = download_blob(token, cd_sha)
    local_cd_path = File.join(ROOT, "data/closed_days.json")
    merged_cd, local_closed_extra = merge_closed_days(cloud_cd_bytes, local_cd_path)
    atomic_write(local_cd_path, merged_cd.b)
    puts "  <- data/closed_days.json (#{merged_cd.bytesize} bytes, local_extra=#{local_closed_extra})"
  end

  # 2c. User strategy notes lossless merge
  local_notes_extra = false
  if (notes_sha = blobs["data/user_notes.txt"])
    cloud_notes_bytes = download_blob(token, notes_sha)
    local_notes_path = File.join(ROOT, "data/user_notes.txt")
    merged_notes, local_notes_extra = merge_line_history(cloud_notes_bytes, local_notes_path)
    atomic_write(local_notes_path, merged_notes.b)
    puts "  <- data/user_notes.txt (#{merged_notes.bytesize} bytes, local_extra=#{local_notes_extra})"
  end

  # 3. Derived JSON & HTML files
  if (local_only_rows > 0 || local_line_extra || local_closed_extra || local_notes_extra) && !skip_rebuild
    rebuild_local_outputs
  else
    (SYNC_FILES - %w[data/history.sqlite3 data/line_history.txt data/closed_days.json data/user_notes.txt]).each do |rel|
      next unless (b_sha = blobs[rel])
      bytes = download_blob(token, b_sha)
      atomic_write(File.join(ROOT, rel), bytes)
      puts "  <- #{rel} (#{bytes.bytesize} bytes)"
    end
  end

  atomic_write(SHA_FILE, "#{head_sha}\n")
  puts "[cloud-sync] Local synced to #{head_sha[0, 8]}!"
  { updated: true, merged_local: (local_only_rows > 0 || local_line_extra || local_closed_extra || local_notes_extra), head_sha: head_sha }
end

def do_push(token, with_code: false, commit_message: nil, prune_patterns: [])
  # Always pull & merge first so cloud-only updates (overnight min-repo / LINE bot) are never lost!
  pull_res = do_pull(token, force: false, skip_rebuild: false)

  head_sha, base_tree_sha, remote_blobs = fetch_remote_head_and_tree(token)
  targets = SYNC_FILES.dup
  targets.concat(CODE_SYNC_FILES) if with_code

  tree_entries = []
  targets.uniq.each do |rel|
    abs = File.join(ROOT, rel)
    next unless File.file?(abs)
    raw = File.binread(abs)

    # Compare git blob SHA locally (git blob hash = sha1("blob #{size}\0#{content}"))
    require "digest/sha1"
    local_blob_sha = Digest::SHA1.hexdigest("blob #{raw.bytesize}\0#{raw}")
    next if remote_blobs[rel] == local_blob_sha

    b_code, b_res = gh_req(token, :post, "/repos/#{REPO}/git/blobs", {
      content: Base64.strict_encode64(raw),
      encoding: "base64"
    })
    raise "Blob upload failed for #{rel}: HTTP #{b_code} #{b_res}" unless b_code == 201

    mode = File.executable?(abs) && rel.end_with?(".sh", ".rb") ? "100755" : "100644"
    tree_entries << {
      path: rel,
      mode: mode,
      type: "blob",
      sha: b_res["sha"]
    }
    puts "  -> #{rel} (#{raw.bytesize} bytes)"
  end

  # Optional remote deletion for explicitly pruned paths/prefixes that no longer exist locally
  prune_patterns.each do |pat|
    remote_blobs.each_key do |rel|
      matched = pat.end_with?("/") ? rel.start_with?(pat) : (rel == pat)
      next unless matched
      next if File.file?(File.join(ROOT, rel))
      tree_entries << {
        path: rel,
        mode: "100644",
        type: "blob",
        sha: nil
      }
      puts "  -x #{rel} (pruned from remote)"
    end
  end

  if tree_entries.empty?
    puts "[cloud-sync] No local changes to push (already synced with #{head_sha[0, 8]})."
    atomic_write(SHA_FILE, "#{head_sha}\n")
    return { pushed: false, head_sha: head_sha, pull_res: pull_res }
  end

  t_code, t_res = gh_req(token, :post, "/repos/#{REPO}/git/trees", {
    base_tree: base_tree_sha,
    tree: tree_entries
  })
  raise "Tree create failed: HTTP #{t_code} #{t_res}" unless t_code == 201

  msg = commit_message || "chore(local-sync): sync data & dashboard #{Time.now.strftime('%Y-%m-%d %H:%M JST')}"
  cm_code, cm_res = gh_req(token, :post, "/repos/#{REPO}/git/commits", {
    message: msg,
    tree: t_res["sha"],
    parents: [head_sha]
  })
  raise "Commit create failed: HTTP #{cm_code} #{cm_res}" unless cm_code == 201

  u_code, u_res = gh_req(token, :patch, "/repos/#{REPO}/git/refs/heads/#{BRANCH}", {
    sha: cm_res["sha"],
    force: false
  })
  raise "Ref update failed: HTTP #{u_code} #{u_res}" unless u_code == 200

  new_sha = cm_res["sha"]
  atomic_write(SHA_FILE, "#{new_sha}\n")
  puts "[cloud-sync] Pushed #{tree_entries.size} file(s) to #{REPO}@#{BRANCH} (#{new_sha[0, 8]}) — Cloudflare Pages auto-deploy triggered!"
  { pushed: true, head_sha: new_sha, pull_res: pull_res }
end

if $PROGRAM_NAME == __FILE__
  cmd = ARGV[0] || "sync"
  soft = ARGV.include?("--soft")
  force = ARGV.include?("--force")
  with_code = ARGV.include?("--with-code")
  msg_idx = ARGV.index("-m")
  custom_msg = msg_idx ? ARGV[msg_idx + 1] : nil
  prune_patterns = []
  ARGV.each_with_index { |a, i| prune_patterns << ARGV[i + 1] if a == "--prune" && ARGV[i + 1] }

  token = load_token
  if token.nil? || token.empty?
    msg = "[cloud-sync] GitHub token not found; skipping cloud sync."
    if soft
      warn msg
      exit 0
    else
      warn msg
      exit 1
    end
  end

  begin
    case cmd
    when "pull"
      do_pull(token, force: force)
    when "push", "sync"
      do_push(token, with_code: with_code, commit_message: custom_msg, prune_patterns: prune_patterns)
    when "status"
      head_sha, = fetch_remote_head_and_tree(token)
      local_sha = File.exist?(SHA_FILE) ? File.read(SHA_FILE).strip : "(none)"
      puts "remote=#{head_sha[0, 8]} local=#{local_sha[0, 8]} synced=#{head_sha == local_sha}"
    else
      warn "Usage: ruby scripts/sync_with_cloud.rb [pull|push|sync|status] [--soft] [--force] [--with-code] [--prune path_or_prefix] [-m msg]"
      exit 1
    end
  rescue StandardError => e
    if soft
      warn "[cloud-sync] Soft-mode warning (continuing offline): #{e.class}: #{e.message}"
      exit 0
    else
      warn "[cloud-sync] ERROR: #{e.class}: #{e.message}"
      exit 1
    end
  end
end
