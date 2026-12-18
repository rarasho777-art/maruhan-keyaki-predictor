#!/usr/bin/env ruby
# frozen_string_literal: true

require "socket"
require "open3"

args = ARGV.dup
AUTO_SYNC = args.delete("--auto-sync") || ENV["AUTO_SYNC"] == "1"
LOCAL_ONLY = args.delete("--local-only") || ENV["LOCAL_ONLY"] == "1"
PUBLIC_BASE = ENV["CLOUDFLARE_PAGES_URL"] || ENV["PUBLIC_URL"] || "https://maruhan-keyaki-predictor.pages.dev"
SYNC_INTERVAL = (ENV["SYNC_INTERVAL"] || 180).to_i # seconds (default: 3 min)
PORT = (args[0] || 8765).to_i

ROOT = File.expand_path("..", __dir__)
WEB_DIR = File.join(ROOT, "web")
INDEX_PATH = File.join(WEB_DIR, "index.html")
HISTORY_PATH = File.join(WEB_DIR, "history.html")
SYNC_SCRIPT = File.join(ROOT, "scripts", "sync_with_cloud.rb")

SYNC_MUTEX = Mutex.new
$last_sync_attempt = Time.at(0)

def trigger_background_pull(min_gap: 60)
  return unless AUTO_SYNC && File.exist?(SYNC_SCRIPT)
  Thread.new do
    next unless SYNC_MUTEX.try_lock
    begin
      now = Time.now
      next if (now - $last_sync_attempt) < min_gap
      $last_sync_attempt = now
      out, err, _status = Open3.capture3("ruby", SYNC_SCRIPT, "pull", "--soft")
      out.each_line { |l| puts l unless l.include?("Already up to date") }
      warn err unless err.strip.empty?
    rescue StandardError => e
      warn "[auto-sync] #{e.message}"
    ensure
      SYNC_MUTEX.unlock
    end
  end
end

if AUTO_SYNC
  Thread.new do
    sleep 2
    loop do
      trigger_background_pull(min_gap: SYNC_INTERVAL - 5)
      sleep SYNC_INTERVAL
    end
  end
end

server = TCPServer.new("127.0.0.1", PORT)
$stdout.sync = true
puts "Dashboard server listening on http://127.0.0.1:#{PORT}/ serving #{WEB_DIR} (auto_sync=#{AUTO_SYNC})"

loop do
  client = server.accept
  Thread.new(client) do |sock|
    begin
      req_line = sock.gets
      next unless req_line
      while (line = sock.gets)
        break if line == "\r\n" || line == "\n"
      end

      raw_target = req_line.split(" ")[1].to_s
      path, query = raw_target.split("?", 2)
      path = path.to_s
      query = query.to_s
      force_local = LOCAL_ONLY || query.split("&").include?("local=1")

      if path == "/favicon.ico"
        sock.write("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
      elsif path =~ %r{\A/data/months/([0-9]{4}-[0-9]{2}|index)\.json\z} || path == "/ai_context.json"
        rel = path.sub(%r{\A/}, "")
        json_file = File.join(WEB_DIR, rel)
        if File.exist?(json_file)
          body = File.binread(json_file)
          header = [
            "HTTP/1.1 200 OK",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: #{body.bytesize}",
            "Cache-Control: no-store",
            "Connection: close",
            "",
            ""
          ].join("\r\n")
          sock.write(header)
          sock.write(body)
        else
          sock.write("HTTP/1.1 404 Not Found\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}")
        end
      elsif !force_local
        dest_path = (path == "/history.html" || path == "/history") ? "/history.html" : "/"
        dest_url = "#{PUBLIC_BASE}#{dest_path}"
        header = [
          "HTTP/1.1 302 Found",
          "Location: #{dest_url}",
          "Cache-Control: no-store",
          "Content-Length: 0",
          "Connection: close",
          "",
          ""
        ].join("\r\n")
        sock.write(header)
      else
        # Trigger lightweight non-blocking cloud check if stale (>60s)
        trigger_background_pull(min_gap: 60) if AUTO_SYNC
        target = (path == "/history.html" || path == "/history") && File.exist?(HISTORY_PATH) ? HISTORY_PATH : INDEX_PATH
        body = File.binread(target)
        header = [
          "HTTP/1.1 200 OK",
          "Content-Type: text/html; charset=utf-8",
          "Content-Length: #{body.bytesize}",
          "Cache-Control: no-store",
          "Connection: close",
          "",
          ""
        ].join("\r\n")
        sock.write(header)
        sock.write(body)
      end
    rescue StandardError => e
      warn "Request error: #{e.message}"
    ensure
      sock.close rescue nil
    end
  end
end
