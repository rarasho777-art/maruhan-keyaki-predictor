#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "open3"
require "digest"
require "fileutils"

ROOT = File.expand_path("..", __dir__)
DATA_DIR = File.join(ROOT, "data")
DB_PATH = File.join(DATA_DIR, "history.sqlite3")
POSTS_JSON = ARGV[0] || File.join(DATA_DIR, "x_posts_input.json")

FileUtils.mkdir_p(DATA_DIR)

# Calibrated pachislot hint keyword dictionary for マルハン水戸けやき台店
# Covers @bugten_maruhan (ナスノ店長) & @nasp_kyk (ナスP考察) vocabulary + all Hanahana & Juggler variants.
HINT_DICTIONARY = {
  "マイジャグラーVI" => ["マイジャグラーVI", "マイジャグラーⅥ", "マイジャグVI", "マイジャグⅥ", "マイⅥ", "マイ6", "Ⅴ/Ⅵ"],
  "マイジャグラーV" => ["マイジャグラーV", "マイジャグラーⅤ", "マイジャグV", "マイジャグⅤ", "マイⅤ", "マイ5", "Ⅴ/Ⅵ"],
  "マイジャグラー" => ["マイジャグ", "マイジャグラー", "🐯"],
  "ゴーゴージャグラー" => ["ゴージャグ", "ゴーゴージャグラー"],
  "ハッピージャグラー" => ["ハッピー", "ハピジャグ", "ハッピージャグラー"],
  "ファンキージャグラー" => ["ファンキー", "ファンキージャグラー"],
  "ジャグラーガールズ" => ["ジャグラーガールズ", "ガールズ"],
  "アイムジャグラー" => ["アイム", "Sアイム", "ネオアイム"],
  "ミスタージャグラー" => ["ミスタージャグラー", "ミスジャグ"],
  "ウルトラミラクルジャグラー" => ["ウルトラミラクル", "ウルミラ", "ミラクルジャグラー"],
  "ジャグラー" => ["ジャグ", "ペカ", "GOGO", "ピエロ", "ブドウ", "🤡"],
  "ニューキングハナハナ" => ["ニューキングハナハナ", "ニューキング", "ニューキン"],
  "キングハナハナ" => ["キングハナハナ", "キンハナ"],
  "ドラゴンハナハナ" => ["ドラゴンハナハナ", "ドラハナ", "閃光"],
  "スターハナハナ" => ["スターハナハナ", "スタハナ"],
  "ハナハナホウオウ" => ["ハナハナホウオウ", "天翔", "鳳凰"],
  "ハナハナ" => ["ハナハナ", "ハイビスカス", "チカ", "🌺", "ハナ"],
  "北斗" => ["北斗", "ケンシロウ", "ラオウ", "トキ", "無想転生", "転生"],
  "モンキーターン" => ["モンキー", "波多野", "青島", "艇王", "SG"],
  "からくりサーカス" => ["からくり", "サーカス", "運命の一劇"],
  "東京喰種" => ["喰種", "グール", "カネキ", "金木", "東京喰種"],
  "炎炎ノ消防隊" => ["炎炎", "消防", "森羅", "シンラ", "アドラ"],
  "戦国乙女" => ["乙女", "戦国乙女", "ヨシテル"],
  "化物語" => ["化物語", "阿良々木", "怪異"],
  "吉宗" => ["吉宗", "真打吉宗", "将軍"],
  "カバネリ" => ["カバネリ", "甲鉄城", "海門"],
  "ゴッドイーター" => ["ゴッドイーター", "リザレクション"],
  "モンスターハンター" => ["モンハン", "モンスターハンター", "サンブレイク"],
  "新鬼武者" => ["鬼武者", "蒼鬼"],
  "ソードアート" => ["SAO", "ソードアート", "ガンゲイル", "GGO"],
  "ゴジラ対エヴァンゲリオン" => ["ゴジエヴァ", "ゴジラ", "エヴァ"],
  "アズールレーン" => ["アズレン", "アズール"],
  "スーパーブラックジャック" => ["ブラックジャック", "SBJ"],
  "魔法少女" => ["まどか", "マギアレコード", "マギカ"],
  "沖ドキ" => ["沖ドキ", "沖ドキBLACK", "カナちゃん", "DUO", "円島"],
  "ヴァルヴレイヴ" => ["ヴヴヴ", "ヴァルヴレイヴ"],
  "かぐや様" => ["かぐや", "告らせたい"],
  "番長" => ["番長", "番長番付", "いざ！番長"],
  "ノーマル・BT機" => ["ノーマルＡタイプ", "ノーマルAタイプ", "ボーナストリガー", "BT機", "タコスロ", "いせかる", "異世界かるてっと", "サンダーV", "ディスクアップ", "新ハナビ", "ハーレムエース", "SHAKE"]
}.freeze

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

def ensure_table
  run_sql(<<~SQL)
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
  SQL
end

def extract_hints(text)
  hints = {
    machines: [],
    matsu: [],
    keywords: [],
    unit_refs: []
  }

  specific_jugglers = %w[マイジャグラーVI マイジャグラーV マイジャグラー ゴーゴージャグラー ハッピージャグラー ファンキージャグラー ジャグラーガールズ アイムジャグラー ミスタージャグラー ウルトラミラクルジャグラー]
  specific_hanahanas = %w[ニューキングハナハナ キングハナハナ ドラゴンハナハナ スターハナハナ ハナハナホウオウ]
  matched_specific_juggler = false
  matched_specific_hanahana = false

  # Strip longer compound names before checking shorter overlapping machine names
  text_without_newking = text.gsub(/ニューキングハナハナ|ニューキング/, "")

  HINT_DICTIONARY.each do |machine_key, words|
    if machine_key == "ジャグラー"
      series_mention = text.match?(/ジャグラー(?:全体|示唆|コーナー|シリーズ|から|にも|系)/)
      next if matched_specific_juggler && !series_mention
    elsif machine_key == "ハナハナ"
      series_mention = text.match?(/ハナハナ[🌺\s]*(?:シリーズ|積極導入|全体|コーナー|系|の中)/)
      next if matched_specific_hanahana && !series_mention
    end

    scan_text = machine_key == "キングハナハナ" ? text_without_newking : text
    matched = words.select { |w| scan_text.downcase.include?(w.downcase) }
    unless matched.empty?
      matched_specific_juggler = true if specific_jugglers.include?(machine_key)
      matched_specific_hanahana = true if specific_hanahanas.include?(machine_key)
      hints[:machines] << { target: machine_key, matched_words: matched }
    end
  end

  # Check explicit 末尾 hints (supports 末尾7 / 末尾⑦ / 末尾④)
  circled_map = { "⓪" => 0, "①" => 1, "②" => 2, "③" => 3, "④" => 4, "⑤" => 5, "⑥" => 6, "⑦" => 7, "⑧" => 8, "⑨" => 9 }
  text.scan(/末尾\s*([0-9０-９⓪①②③④⑤⑥⑦⑧⑨])/) do |m|
    ch = m[0]
    d = circled_map.key?(ch) ? circled_map[ch] : ch.tr("０-９", "0-9").to_i
    hints[:matsu] << d unless hints[:matsu].include?(d)
  end

  # Extract explicit unit numbers or unit ranges mentioned (e.g. 478番台, 673-675)
  text.scan(/(\d{2,4})\s*番台/) do |m|
    u = m[0].to_i
    hints[:unit_refs] << u if u > 0 && !hints[:unit_refs].include?(u)
  end
  text.scan(/(\d{3})\s*[-〜～]\s*(\d{3})/) do |a, b|
    ua = a.to_i
    ub = b.to_i
    if ub > ua && (ub - ua) <= 6
      (ua..ub).each { |u| hints[:unit_refs] << u unless hints[:unit_refs].include?(u) }
    end
  end

  # Check strategic pachislot terms & Maruhan Mito Keyakidai empirical signal rules
  text_for_kw = text.gsub(/全台設置/, "").gsub(/盛り上げ/, "")
  %w[
    全台 全台系 並び 3台並び 4台並び 塊 末尾 ゾロ目 角台 据え置き 上げ リセット 新台 新台入替 増台 新装開店 配置変更 店休 店休日
    大型設備変更 充電完了 Charging\ Complete 周年 周年月間 Since2016.12.29 オススメ 注目 示唆
    全身全霊 白軍手 新・旧どちらも良し ﾄﾞｽｺｲ 相撲 ✋ 🍆 🐦 🧩 🌺 🤡 👀
    ⑦の付く日 ⑤の付く日 ④の付く日 ①の付く日
    円島 リクエスト台 毎日推し 毎日探せ ポスト解析 仕掛け考察 結果振り返り オンライン抽選
    ナスノ ナスP マルハン水戸けやき台
  ].each do |kw|
    hints[:keywords] << kw if text_for_kw.include?(kw)
  end

  hints
end

def detect_is_manager(p, content, author_name, post_url)
  return 1 if p["is_manager"] == true || p["is_urajima"] == true
  return 1 if post_url.downcase.include?("bugten_maruhan")
  return 1 if author_name.include?("bugten_maruhan") || author_name.include?("ナスノ") || author_name.include?("店長")
  return 0 if post_url.downcase.include?("nasp_kyk") || author_name.include?("nasp_kyk") || author_name.include?("ナスP")
  return 1 if content.include?("ナスノ") || content.include?("白軍手") || content.include?("マルハン水戸けやき台店です")
  0
end

def normalize_author(author_name, post_url, is_manager, content)
  return author_name unless author_name.empty?
  if post_url.downcase.include?("bugten_maruhan") || is_manager == 1
    "ナスノ店長 (@bugten_maruhan)"
  elsif post_url.downcase.include?("nasp_kyk") || content.include?("仕掛け考察") || content.include?("結果振り返り")
    "ナスP (@nasp_kyk)"
  else
    "マルハン水戸けやき台 X"
  end
end

ensure_table

unless File.exist?(POSTS_JSON)
  puts JSON.pretty_generate({ status: "no_input_file", path: POSTS_JSON })
  exit 0
end

posts = JSON.parse(File.read(POSTS_JSON, encoding: "UTF-8"))
fetched_at = Time.now.strftime("%Y-%m-%d %H:%M:%S")
sql_lines = ["BEGIN TRANSACTION;"]
imported = 0
summary_items = []

posts.each do |p|
  content = p["content"].to_s.strip
  next if content.empty?
  posted_at = p["posted_at"].to_s
  post_url = p["post_url"].to_s
  raw_author = p["author_name"].to_s.strip
  is_mgr = detect_is_manager(p, content, raw_author, post_url)
  author_name = normalize_author(raw_author, post_url, is_mgr, content)
  post_id = p["post_id"].to_s
  post_id = Digest::SHA256.hexdigest("#{posted_at}|#{author_name}|#{content}")[0, 16] if post_id.empty?
  hints = extract_hints(content)

  sql_lines << <<~SQL
    INSERT INTO x_posts (post_id, posted_at, author_name, is_urajima, content, extracted_hints, post_url, fetched_at)
    VALUES (
      #{sql_escape(post_id)},
      #{sql_escape(posted_at)},
      #{sql_escape(author_name)},
      #{is_mgr},
      #{sql_escape(content)},
      #{sql_escape(JSON.generate(hints))},
      #{sql_escape(post_url)},
      #{sql_escape(fetched_at)}
    )
    ON CONFLICT(post_id) DO UPDATE SET
      posted_at=excluded.posted_at,
      author_name=excluded.author_name,
      is_urajima=excluded.is_urajima,
      content=excluded.content,
      extracted_hints=excluded.extracted_hints,
      post_url=excluded.post_url,
      fetched_at=excluded.fetched_at;
  SQL
  imported += 1
  summary_items << {
    post_id: post_id,
    posted_at: posted_at,
    author: author_name,
    is_manager: is_mgr == 1,
    machines: hints[:machines].map { |m| m[:target] },
    matsu: hints[:matsu],
    keywords: hints[:keywords].first(10),
    unit_refs: hints[:unit_refs].first(10)
  }
end

sql_lines << "COMMIT;"
run_sql(sql_lines.join("\n"))

puts JSON.pretty_generate({ status: "ok", imported_posts: imported, summary: summary_items })
