#!/usr/bin/env ruby
# frozen_string_literal: true

require "json"
require "open3"
require "date"
require_relative "machine_helper"

ROOT = File.expand_path("..", __dir__)
DATA_DIR = File.join(ROOT, "data")
CONFIG_PATH = File.join(ROOT, "config.json")
ANALYSIS_PATH = File.join(DATA_DIR, "latest_analysis.json")
UNIT_ANALYSIS_PATH = File.join(DATA_DIR, "latest_unit_analysis.json")
DAY_EXP_PATH = File.join(DATA_DIR, "latest_day_expectation.json")
DB_PATH = File.join(DATA_DIR, "history.sqlite3")
OUT_PATH = File.join(DATA_DIR, "sheets_batch.json")

config = JSON.parse(File.read(CONFIG_PATH, encoding: "UTF-8"))
data = JSON.parse(File.read(ANALYSIS_PATH, encoding: "UTF-8"))
unit_data = File.exist?(UNIT_ANALYSIS_PATH) ? JSON.parse(File.read(UNIT_ANALYSIS_PATH, encoding: "UTF-8")) : { "machines" => {}, "all_evaluations" => [] }
day_exp = File.exist?(DAY_EXP_PATH) ? JSON.parse(File.read(DAY_EXP_PATH, encoding: "UTF-8")) : {}

STORE_NAME = config["store_name"] || "マルハン水戸けやき台店"
ERA_START = config["era_start_date"] || "2026-09-01"
ERA_SHORT = ERA_START[5, 5].tr("-", "/").sub(/\A0/, "").gsub("/0", "/")
OLD_EVENT_LABEL = Array(config["old_event_endings"]).map(&:to_s).join("/") + "の日実績"

tj = day_exp["today_judgement"] || {}
by_m = day_exp["by_machine"] || {}
m_order = data["focus_machine_names"] || (data["top_machines"] || []).map { |m| m["machine_name"] }
cov = day_exp["coverage"] || {}

def fmt_signed(n)
  return "-" if n.nil?
  i = n.to_i
  i > 0 ? "+#{i}" : i.to_s
end

def short_verdict(v)
  return "-" unless v
  return "🛌 店休日" if v["verdict"] == "CLOSED"
  "#{v['verdict']}(#{v['score']})"
end

def fmt_streak_cell(st)
  cneg = st["consec_neg_days"].to_i
  neg_g = st["neg_streak_avg_games"].to_i
  streak_str = if cneg >= 3 && neg_g >= 1200
                 " / 🔥#{cneg}連凹み(#{fmt_signed(st['neg_streak_cum_diff'])})"
               elsif cneg >= 2 && neg_g < 1200
                 " / ⚠#{cneg}連低稼働"
               elsif cneg >= 1
                 " / #{cneg}日凹み"
               else
                 ""
               end
  "3日:#{fmt_signed(st['cum3_diff'])}#{streak_str}"
end

# Tab 1: 本日の予想 (全対象機種)
tab1_rows = [
  ["#{STORE_NAME} ハナハナ＆ジャグラー全機種 勝負日判定＆狙い台番号予想（#{ERA_START}〜 実データ＋参考X＋LINE分析）", "", "", "", "", "", "", "", "", ""],
  ["対象日", "#{data['target_date']} (#{data['target_dow']})", "全対象機種総合", "#{tj['verdict_jp'] || '-'} (#{tj['score'] || '-'}点)", "最終更新", data["generated_at"], "蓄積データ", "店舗#{cov['era_hall_days'] || 0}日 / 台番#{cov['era_unit_days'] || 0}日 / X#{cov['era_x_posts'] || 0}件 / LINE#{cov['era_line_messages'] || 0}件", "", ""],
  ["", "", "", "", "", "", "", "", "", ""],
  ["■ 本日の期待度＆勝負判定（全#{m_order.size}機種別・曜日/末尾/X/LINE実測ベース）", "", "", "", "", "", "", "", "", ""],
  ["機種名", "勝負判定", "期待度スコア", "データ根拠", "アクション目安", "判定理由（#{ERA_SHORT}〜実測・X・LINE反映）", "", "", "", ""]
]

m_order.each do |mn|
  md = by_m[mn]
  next unless md
  mt = md["today_judgement"] || {}
  tab1_rows << [
    mn, mt["verdict_jp"].to_s, mt["score"], md["note"].to_s, mt["advice"].to_s,
    (mt["reasons"] || []).join(" / "), "", "", "", ""
  ]
end
tab1_rows << [
  "全対象機種総合（参考）", tj["verdict_jp"].to_s, tj["score"], "#{ERA_SHORT}〜#{cov['era_hall_days'] || 0}日総合", tj["advice"].to_s,
  (tj["reasons"] || []).join(" / "), "", "", "", ""
]

tab1_rows << ["", "", "", "", "", "", "", "", "", ""]
tab1_rows << ["■ 本日の狙い台番号ランキング（全対象機種別・3連以上凹み上げ/機種別小役モデル反映）", "", "", "", "", "", "", "", "", ""]
tab1_rows << ["機種名", "順位", "狙い台番", "ランク", "スコア", "最新日差枚", "G数・合算・推計小役", "3日累計 / 連凹み", "高設定/隠れV", "狙い根拠（#{ERA_SHORT}〜純粋データ学習）"]

m_order.each do |m_name|
  u_info = unit_data.dig("machines", m_name)
  next unless u_info
  k_lbl = u_info["koyaku_label"] || "小役"
  (u_info["top_picks"] || []).each do |u|
    st = u["stats"]
    k_str = st["latest_koyaku"] ? " #{k_lbl}1/#{st['latest_koyaku']}" : ""
    prob_str = "#{st['latest_games']}G 合算#{st['latest_gassan']} B#{st['latest_bb_prob'] || '-'} R#{st['latest_rb_prob'] || '-'}#{k_str}"
    tab1_rows << [
      m_name, "#{u['rank']}位", "#{u['unit_no']}番", u["grade"], u["score"],
      fmt_signed(st["latest_diff"]), prob_str,
      fmt_streak_cell(st),
      "高#{st['high_est_days']}回 / 隠れV#{st['hidden_v_days']}回",
      (u["reasons"] || []).join(" / ")
    ]
  end
end

tab1_rows << ["", "", "", "", "", "", "", "", "", ""]
tab1_rows << ["■ 向こう7日間の勝負度カレンダー（GO=68+ / PLAY=54+ / CAUTION=42+ / SKIP<42）", "", "", "", "", "", "", "", "", ""]
tab1_rows << ["日付", "曜日", "全対象機種総合", "最も強い機種1", "最も強い機種2", "回避注意機種", "特記・理由", "", "", ""]

f_comb = day_exp["forecast_7d"] || []
7.times do |i|
  fc = f_comb[i]
  next unless fc
  if fc["verdict"] == "CLOSED"
    reason = fc["closed_reason"].to_s.empty? ? "店休日" : fc["closed_reason"].to_s
    tab1_rows << [fc["date"], fc["dow"], "🛌 店休日", "-", "-", "-", reason, "", "", ""]
    next
  end
  m_vals = m_order.map { |mn| by_m.dig(mn, "forecast_7d", i) }
  pairs = m_order.zip(m_vals).reject { |_, v| v.nil? || v["score"].nil? }.sort_by { |_, v| -v["score"].to_f }
  best1 = pairs[0]
  best2 = pairs[1]
  worst = pairs.last
  tab1_rows << [
    fc["date"], fc["dow"],
    short_verdict(fc),
    best1 ? "#{MachineHelper.short_name(best1[0])}(#{best1[1]['score']}点)" : "-",
    best2 ? "#{MachineHelper.short_name(best2[0])}(#{best2[1]['score']}点)" : "-",
    worst && worst[1]["score"].to_f < 48 ? "#{MachineHelper.short_name(worst[0])}(#{worst[1]['score']}点)" : "-",
    (fc["reasons"] || []).first(2).join(" / "),
    "", "", ""
  ]
end

tab1_rows << ["", "", "", "", "", "", "", "", "", ""]
tab1_rows << ["■ 機種別 勝負すべき日 TOP3 vs ダメな日（回避） WORST3（#{ERA_SHORT}〜）", "", "", "", "", "", "", "", "", ""]
tab1_rows << ["機種名", "勝負日1位", "勝負日2位", "勝負日3位", "", "ダメ日1位", "ダメ日2位", "ダメ日3位", "店休明け実績", ""]

m_order.each do |mn|
  md = by_m[mn]
  next unless md
  fmt_c = ->(c) { c ? "#{c['label']}(#{c['strength_score']}点/#{fmt_signed(c['avg_diff'])}枚)" : "-" }
  b = md["best_conditions"] || []
  w = md["worst_conditions"] || []
  pc = md.dig("special_stats", "post_closed")
  tab1_rows << [
    mn, fmt_c.call(b[0]), fmt_c.call(b[1]), fmt_c.call(b[2]), "",
    fmt_c.call(w[0]), fmt_c.call(w[1]), fmt_c.call(w[2]),
    pc ? "#{pc['strength_score']}点(#{fmt_signed(pc['avg_diff'])}枚)" : "-", ""
  ]
end

tab1_rows << ["", "", "", "", "", "", "", "", "", ""]
tab1_rows << ["■ 参考X（@bugten_maruhan/@nasp_kyk）・公式LINE 示唆タイプ別実績（#{ERA_SHORT}〜）", "", "", "", "", "", "", "", "", ""]
tab1_rows << ["示唆タイプ", "媒体", "該当数", "総合期待度", "店舗勝率", "対象機種平均差枚", "", "", "", ""]
(day_exp["x_signal_stats_era"] || []).each do |xs|
  next if xs["days_hall"].to_i == 0
  tab1_rows << [
    xs["label"], xs["source"] || "X", "#{xs['days_hall']}日", xs["strength_score"], "#{xs['hall_pos_rate']}%",
    xs["focus_avg_diff"].nil? ? "-" : "#{fmt_signed(xs['focus_avg_diff'])}枚", "", "", "", ""
  ]
end

tab1_rows << ["", "", "", "", "", "", "", "", "", ""]
tab1_rows << ["■ 自動学習＆精度サマリ（#{ERA_SHORT}〜純粋データ学習）", "", "", "", "", "", "", "", "", ""]
tab1_rows << ["機種名", "小役モデル", "検証日数", "TOP3勝率", "TOP3高設定率", "機種平均比エッジ", "最重視傾向(学習済)", "学習インサイト", "", ""]
m_order.each do |m_name|
  u_info = unit_data.dig("machines", m_name)
  l = u_info && u_info["learning"]
  next unless l
  top_w = (l["weights"] || []).first(2).map { |w| "#{w['label']}(#{w['pct']}%)" }.join("・")
  tab1_rows << [
    m_name, u_info["koyaku_model_label"].to_s, "#{l['eval_days']}日", "#{l['top3_win_rate']}%", "#{l['top3_high_rate']}%",
    "#{l['avg_edge_medals'] >= 0 ? '+' : ''}#{l['avg_edge_medals']}枚", top_w, l["learned_insight"], "", ""
  ]
end

# Tab 2: 日別データ履歴
tab2_rows = [["日付", "曜日", "総差枚", "平均差枚", "平均G", "ピックアップ機種・末尾", "みんレポURL"]]
all_daily_json, = Open3.capture3("sqlite3", "-json", DB_PATH, "SELECT date, dow, total_diff, avg_diff, avg_games, raw_picks, report_url FROM daily_results WHERE date >= '#{ERA_START}' ORDER BY date DESC;")
all_daily = all_daily_json.strip.empty? ? [] : JSON.parse(all_daily_json)
all_daily.each do |d|
  tab2_rows << [
    d["date"], d["dow"],
    d["total_diff"].nil? ? "-" : d["total_diff"],
    d["avg_diff"].nil? ? "-" : d["avg_diff"],
    d["avg_games"].nil? ? "-" : d["avg_games"],
    d["raw_picks"].to_s, d["report_url"].to_s
  ]
end

# Tab 3: 機種別傾向
tab3_rows = [["機種名", "カテゴリ", "本日スコア", "#{ERA_SHORT}〜選出", "直近30日", "直近90日", "☆/◎(最強)", "◯(強)", "▲(注目)", OLD_EVENT_LABEL, "最終選出日", "平均周期(日)"]]
(data["all_active_machines"] || []).each do |m|
  st = m["stats"] || {}
  tab3_rows << [
    m["machine_name"], m["category"], m["score"],
    st["total_hits"], st["hits_30d"], st["hits_90d"],
    st["star"], st["circle"], st["triangle"],
    st["event_hits"], st["last_hit_date"], st["avg_interval_days"] || "-"
  ]
end

# Tab 4: X・LINE示唆ログ
tab4_rows = [["配信日時", "媒体・発信者", "区分", "抽出ヒント", "キーワード", "本文", "URL/対象日"]]
all_x_json, = Open3.capture3("sqlite3", "-json", DB_PATH, "SELECT posted_at, author_name, is_urajima, content, extracted_hints, post_url FROM x_posts ORDER BY posted_at DESC, fetched_at DESC;")
all_x = all_x_json.strip.empty? ? [] : JSON.parse(all_x_json)
all_line_json, = Open3.capture3("sqlite3", "-json", DB_PATH, "SELECT sent_date, sent_time, target_date, is_morning, sender, content, extracted_hints FROM line_messages WHERE sent_date >= '#{ERA_START}' ORDER BY sent_date DESC, sent_time DESC;")
all_line = all_line_json.strip.empty? ? [] : JSON.parse(all_line_json)

combined_feed = []
all_x.each do |xp|
  hints = begin JSON.parse(xp["extracted_hints"].to_s) rescue {} end
  m_hints = (hints["machines"] || []).map { |h| "#{h['target']}(#{(h['matched_words'] || []).join(',')})" }.join(" / ")
  kws = (hints["keywords"] || []).join(", ")
  role_lbl = xp["is_urajima"].to_i == 1 ? "店長(@bugten_maruhan)" : "考察(@nasp_kyk等)"
  combined_feed << {
    ts: xp["posted_at"].to_s,
    row: [xp["posted_at"].to_s, "X: #{xp['author_name']}", role_lbl, m_hints.empty? ? "-" : m_hints, kws.empty? ? "-" : kws, xp["content"].to_s, xp["post_url"].to_s]
  }
end
all_line.each do |lm|
  hints = begin JSON.parse(lm["extracted_hints"].to_s) rescue {} end
  h_str = hints.map { |k, v| "#{k}(#{v.join(',')})" }.join(" / ")
  ts = "#{lm['sent_date']} #{lm['sent_time']}"
  combined_feed << {
    ts: ts,
    row: [ts, "LINE: 公式", lm["is_morning"].to_i == 1 ? "朝配信(当日対象)" : "夜配信(翌日対象)", h_str.empty? ? "-" : h_str, "-", lm["content"].to_s, "対象日: #{lm['target_date']}"]
  }
end
combined_feed.sort_by { |e| e[:ts] }.reverse.each { |e| tab4_rows << e[:row] }

# Tab 5: 台番データ＆検証ログ
total_latest_units = m_order.sum { |mn| Array(unit_data.dig("machines", mn, "all_units_by_number")).size }
tab5_rows = [
  ["■ 前日（最新取得日）全#{total_latest_units}台 詳細データ一覧（台番号昇順・個別列）", "", "", "", "", "", "", "", "", "", "", "", "", "", "", "", "", ""],
  ["機種名", "データ日付", "台番", "総回転数", "差枚数", "出率(%)", "BB回数", "BB確率", "RB回数", "RB確率", "合算確率", "推計ベル/ブドウ", "前日挙動判定", "本日予想順位", "本日ランク", "本日スコア", "3日累計 / 連凹み", "狙い根拠・警戒"]
]
m_order.each do |m_name|
  u_info = unit_data.dig("machines", m_name)
  next unless u_info
  k_lbl = u_info["koyaku_label"] || "小役"
  (u_info["all_units_by_number"] || []).sort_by { |u| u["unit_no"].to_i }.each do |u|
    st = u["stats"] || {}
    flags = []
    flags << "高設定挙動" if st["latest_is_high"]
    flags << "隠れV不発" if st["latest_is_hidden_v"]
    flags << "誤爆罠注意" if st["latest_is_trap"]
    flag_str = flags.empty? ? "-" : flags.join(" / ")
    k_str = st["latest_koyaku"] ? "1/#{st['latest_koyaku']} (#{k_lbl})" : "-"
    pr_val = st["latest_payout_rate"].nil? ? "-" : st["latest_payout_rate"]
    tab5_rows << [
      m_name, st["latest_date"].to_s, u["unit_no"].to_i,
      st["latest_games"].to_i, st["latest_diff"].to_i, pr_val,
      st["latest_bb"].to_i, st["latest_bb_prob"] || "-",
      st["latest_rb"].to_i, st["latest_rb_prob"] || "-",
      st["latest_gassan"] || "-", k_str, flag_str,
      u["rank"].to_i, u["grade"].to_s, u["score"].to_f,
      fmt_streak_cell(st), (u["reasons"] || []).join(" / ")
    ]
  end
end

tab5_rows << Array.new(18, "")
tab5_rows << ["■ 毎日の答え合わせ・精度検証ログ（#{ERA_SHORT}〜純粋データ学習）"] + Array.new(17, "")
tab5_rows << ["検証日", "曜日", "機種名", "予想TOP3台番", "予想TOP3平均差枚", "機種平均差枚", "機種比エッジ", "TOP3プラス台数", "TOP3高設定挙動", "TOP5平均差枚"] + Array.new(8, "")
(unit_data["all_evaluations"] || []).first(90).each do |ev|
  ev_denom = [Array(ev["top3_units"]).size, 1].max
  tab5_rows << [
    ev["date"], ev["dow"], ev["machine_name"],
    (ev["top3_units"] || []).map { |n| "#{n}番" }.join(", "),
    ev["top3_avg_diff"], ev["machine_avg_diff"],
    "#{ev['edge_medals'] >= 0 ? '+' : ''}#{ev['edge_medals']}",
    "#{ev['top3_win_count']}/#{ev_denom}", "#{ev['top3_high_count']}/#{ev_denom}", ev["top5_avg_diff"]
  ] + Array.new(8, "")
end

# Dynamic Matrix Tabs (one per discovered focus machine with unit data)
DOW_JP_S = %w[日 月 火 水 木 金 土].freeze
matrix_ops = []
matrix_row_counts = {}

m_order.each do |m_name|
  tab_title = "差枚_#{MachineHelper.short_name(m_name)}".gsub(%r{[:\\/?*\[\]]}, "")[0, 28]
  esc_m = m_name.gsub("'", "''")
  m_json, = Open3.capture3(
    "sqlite3", "-json", DB_PATH,
    "SELECT date, unit_no, diff_medals FROM unit_daily_results WHERE date >= '#{ERA_START}' AND machine_name = '#{esc_m}' ORDER BY date DESC, unit_no ASC;"
  )
  m_rows = m_json.strip.empty? ? [] : JSON.parse(m_json)
  next if m_rows.empty?

  dates_desc = m_rows.map { |r| r["date"] }.uniq.sort.reverse
  units_sorted = m_rows.map { |r| r["unit_no"].to_i }.uniq.sort

  grid = {}
  unit_sum = Hash.new(0)
  unit_cnt = Hash.new(0)
  unit_pos = Hash.new(0)
  day_sum = Hash.new(0)
  day_cnt = Hash.new(0)
  day_pos = Hash.new(0)

  m_rows.each do |r|
    d = r["date"]
    u = r["unit_no"].to_i
    v = r["diff_medals"].to_i
    grid[[d, u]] = v
    unit_sum[u] += v
    unit_cnt[u] += 1
    unit_pos[u] += 1 if v > 0
    day_sum[d] += v
    day_cnt[d] += 1
    day_pos[d] += 1 if v > 0
  end

  total_all = m_rows.sum { |r| r["diff_medals"].to_i }
  avg_all = m_rows.empty? ? 0 : (total_all.to_f / m_rows.size).round(0)
  all_pos_rate = m_rows.empty? ? 0.0 : (m_rows.count { |r| r["diff_medals"].to_i > 0 }.to_f / m_rows.size * 100).round(1)

  date_headers = dates_desc.map { |d| "#{d.slice(5, 5).tr('-', '/')}(#{DOW_JP_S[Date.parse(d).wday]})" }
  header_cols = ["台番", "#{ERA_SHORT}〜累計", "#{ERA_SHORT}〜平均", "プラス率"] + date_headers
  col_width = header_cols.size

  title_row = Array.new(col_width, "")
  title_row[0] = "■ #{m_name} 台番別×日付別 差枚数（#{ERA_START}〜・左ほど最新日／全#{dates_desc.size}日・#{units_sorted.size}台）"

  day_avg_row = ["機種平均", total_all, avg_all, "#{all_pos_rate}%"] + dates_desc.map do |d|
    day_cnt[d] > 0 ? (day_sum[d].to_f / day_cnt[d]).round(0) : ""
  end
  day_pos_row = ["プラス台数", "-", "-", "-"] + dates_desc.map do |d|
    day_cnt[d] > 0 ? "#{day_pos[d]}/#{day_cnt[d]}" : ""
  end

  rows_out = [title_row, header_cols, day_avg_row, day_pos_row]
  units_sorted.each do |u|
    u_avg = unit_cnt[u] > 0 ? (unit_sum[u].to_f / unit_cnt[u]).round(0) : ""
    u_pr = unit_cnt[u] > 0 ? "#{(unit_pos[u].to_f / unit_cnt[u] * 100).round(1)}%" : "-"
    rows_out << ["#{u}番", unit_sum[u], u_avg, u_pr] + dates_desc.map { |d| grid.key?([d, u]) ? grid[[d, u]] : "" }
  end

  matrix_ops << { "op" => "write", "range" => "'#{tab_title}'!A1", "data" => rows_out }
  matrix_row_counts[tab_title] = { rows: units_sorted.size + 4, cols: col_width }
end

batch_ops = [
  { "op" => "write", "range" => "'本日の予想'!A1", "data" => tab1_rows },
  { "op" => "write", "range" => "'日別データ履歴'!A1", "data" => tab2_rows },
  { "op" => "write", "range" => "'機種別傾向'!A1", "data" => tab3_rows },
  { "op" => "write", "range" => "'X示唆ログ'!A1", "data" => tab4_rows },
  { "op" => "write", "range" => "'台番データ＆検証ログ'!A1", "data" => tab5_rows }
] + matrix_ops

File.write(OUT_PATH, JSON.pretty_generate(batch_ops))
puts JSON.pretty_generate({
  status: "ok",
  batch_file: OUT_PATH,
  rows: {
    predictions: tab1_rows.size,
    daily_history: tab2_rows.size,
    machine_stats: tab3_rows.size,
    x_and_line_logs: tab4_rows.size,
    unit_and_eval: tab5_rows.size
  }.merge(matrix_row_counts)
})
