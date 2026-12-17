# frozen_string_literal: true

require "json"
require "date"

# Shared machine matching, normalization, koyaku-model resolution, and display helpers
# used consistently across all Ruby scripts in maruhan-keyaki-predictor.
module MachineHelper
  module_function

  def normalize_machine_name(name)
    s = name.to_s.dup
    s.gsub!("\u3000", " ")
    s.tr!("０-９Ａ-Ｚａ-ｚ", "0-9A-Za-z")
    s.gsub!("Ⅷ", "VIII")
    s.gsub!("Ⅶ", "VII")
    s.gsub!("Ⅵ", "VI")
    s.gsub!("Ⅴ", "V")
    s.gsub!("Ⅳ", "IV")
    s.gsub!("Ⅲ", "III")
    s.gsub!("Ⅱ", "II")
    s.gsub!("Ⅰ", "I")
    s.gsub!(/[‐‑‒–—―−]/, "-")
    s.gsub!(/\s+/, " ")
    s.strip
  end

  def focus_patterns(config)
    pats = Array(config["focus_machine_patterns"]).map(&:to_s).reject(&:empty?)
    pats.empty? ? %w[ハナハナ ジャグラー] : pats
  end

  def exclude_patterns(config)
    Array(config["focus_exclude_patterns"]).map(&:to_s).reject(&:empty?)
  end

  def focus_machine?(name, config)
    norm = normalize_machine_name(name)
    return false if norm.empty?
    retired = Array(config["retired_machines"]).map { |m| normalize_machine_name(m) }
    return false if retired.include?(norm)
    return false if exclude_patterns(config).any? { |ex| norm.include?(ex) }

    focus_patterns(config).any? { |p| norm.include?(p) }
  end

  def machine_category(name)
    norm = normalize_machine_name(name)
    if norm.include?("ハナハナ")
      "ハナハナ"
    elsif norm.include?("ジャグラー")
      "ジャグラー"
    elsif norm.include?("ハナビ") || norm.include?("バーサス") || norm.include?("ディスク") || norm.include?("パルサー")
      "Aタイプ・ノーマル"
    elsif norm.start_with?("L") || norm.include?("スマスロ") || norm.include?("スマート沖スロ")
      "スマスロ"
    else
      "AT・その他"
    end
  end

  # Resolve the calibrated koyaku model key + definition from data/custom_rules.json.
  # Specific models are checked before fallback models (is_fallback: true).
  def resolve_koyaku_model(machine_name, rules)
    norm = normalize_machine_name(machine_name)
    models = rules["koyaku_models"] || {}

    ordered_keys = models.keys.sort_by { |k| models[k]["is_fallback"] ? 1 : 0 }
    ordered_keys.each do |key|
      m = models[key]
      pats = Array(m["match_patterns"]).map { |p| normalize_machine_name(p) }
      excl = Array(m["exclude_patterns"]).map { |p| normalize_machine_name(p) }
      next if pats.empty?
      next if excl.any? { |e| !e.empty? && norm.include?(e) }
      return [key, m] if pats.any? { |p| !p.empty? && norm.include?(p) }
    end

    if norm.include?("ジャグラー") && models["juggler_default"]
      return ["juggler_default", models["juggler_default"]]
    elsif models["hanahana_default"]
      return ["hanahana_default", models["hanahana_default"]]
    end

    first_k = models.keys.first
    [first_k, models[first_k]]
  end

  def koyaku_model_key(machine_name, rules)
    resolve_koyaku_model(machine_name, rules)[0]
  end

  def koyaku_model(machine_name, rules)
    resolve_koyaku_model(machine_name, rules)[1]
  end

  def rb_thresholds(machine_name, rules)
    m = koyaku_model(machine_name, rules) || {}
    {
      s6: (m["rb_s6"] || 260.0).to_f,
      s5: (m["rb_s5"] || 295.0).to_f,
      s4: (m["rb_s4"] || 335.0).to_f,
      bad: (m["rb_bad"] || 420.0).to_f
    }
  end

  def x_targets_for(machine_name)
    norm = normalize_machine_name(machine_name)
    targets = []
    if norm.include?("ニューキングハナハナ")
      targets.concat(%w[ニューキングハナハナ ハナハナ])
    elsif norm.include?("キングハナハナ")
      targets.concat(%w[キングハナハナ ハナハナ])
    elsif norm.include?("ドラゴンハナハナ")
      targets.concat(%w[ドラゴンハナハナ ハナハナ])
    elsif norm.include?("スターハナハナ")
      targets.concat(%w[スターハナハナ ハナハナ])
    elsif norm.include?("ハナハナ")
      targets << "ハナハナ"
    elsif norm.include?("マイジャグラーVI")
      targets.concat(%w[マイジャグラーVI マイジャグラー ジャグラー])
    elsif norm.include?("マイジャグラーV")
      targets.concat(%w[マイジャグラーV マイジャグラー ジャグラー])
    elsif norm.include?("マイジャグラー")
      targets.concat(%w[マイジャグラー ジャグラー])
    elsif norm.include?("ゴーゴージャグラー")
      targets.concat(%w[ゴーゴージャグラー ジャグラー])
    elsif norm.include?("ハッピージャグラー")
      targets.concat(%w[ハッピージャグラー ジャグラー])
    elsif norm.include?("ファンキージャグラー")
      targets.concat(%w[ファンキージャグラー ジャグラー])
    elsif norm.include?("ジャグラーガールズ")
      targets.concat(%w[ジャグラーガールズ ジャグラー])
    elsif norm.include?("アイムジャグラー")
      targets.concat(%w[アイムジャグラー ジャグラー])
    elsif norm.include?("ミスタージャグラー")
      targets.concat(%w[ミスタージャグラー ジャグラー])
    elsif norm.include?("ウルトラミラクルジャグラー")
      targets.concat(%w[ウルトラミラクルジャグラー ジャグラー])
    elsif norm.include?("ジャグラー")
      targets << "ジャグラー"
    end
    targets.uniq
  end

  def short_name(machine_name)
    norm = normalize_machine_name(machine_name)
    case norm
    when /ニューキングハナハナ/ then "ニューキンV"
    when /キングハナハナ/ then "キンハナ"
    when /ドラゴンハナハナ/ then "ドラハナ閃光"
    when /スターハナハナ/ then "スタハナ"
    when /ハナハナホウオウ/ then "鳳凰天翔"
    when /マイジャグラーVI/ then "マイジャグVI"
    when /マイジャグラーV\b/ then "マイジャグV"
    when /ハッピージャグラー/ then "ハッピーVIII"
    when /ファンキージャグラー/ then "ファンキー2"
    when /ゴーゴージャグラー/ then "ゴージャグ3"
    when /ジャグラーガールズ/ then "ガールズSS"
    when /ネオアイムジャグラー/ then "ネオアイム"
    when /アイムジャグラー/ then "アイムEX"
    when /ミスタージャグラー/ then "ミスター"
    when /ウルトラミラクルジャグラー/ then "ウルミラ"
    else
      norm.length > 10 ? "#{norm[0, 9]}…" : norm
    end
  end

  # Dynamically discover active focus machines from unit_daily_results (preferred) and daily_picks,
  # sorted cleanly: ハナハナ系 (descending unit count) -> ジャグラー系 (descending unit count).
  def discover_focus_machines(unit_rows, pick_rows, config)
    unit_counts_latest = {}
    latest_date_by_m = {}
    unit_rows.each do |r|
      mn = normalize_machine_name(r["machine_name"])
      next unless focus_machine?(mn, config)
      d = r["date"].to_s
      if latest_date_by_m[mn].nil? || d > latest_date_by_m[mn]
        latest_date_by_m[mn] = d
      end
    end
    unit_rows.each do |r|
      mn = normalize_machine_name(r["machine_name"])
      next unless latest_date_by_m[mn] && r["date"].to_s == latest_date_by_m[mn]
      unit_counts_latest[mn] = (unit_counts_latest[mn] || 0) + 1
    end

    overall_latest = latest_date_by_m.values.max
    cutoff_active = begin
      overall_latest ? (Date.parse(overall_latest) - 14).strftime("%Y-%m-%d") : nil
    rescue StandardError
      nil
    end

    names = if cutoff_active
              latest_date_by_m.select { |_mn, d| d >= cutoff_active }.keys
            else
              latest_date_by_m.keys
            end
    if names.empty?
      pick_rows.each do |p|
        next if p["is_matsu"].to_i == 1
        mn = normalize_machine_name(p["machine_name"])
        next unless focus_machine?(mn, config)
        names << mn unless names.include?(mn)
      end
    end

    # Include any explicitly configured focus_machines if not already discovered
    Array(config["focus_machines"]).each do |fc|
      dn = normalize_machine_name(fc["display_name"])
      names << dn if !dn.empty? && !names.include?(dn)
    end

    names.uniq.sort_by do |mn|
      cat_ord = mn.include?("ハナハナ") ? 0 : (mn.include?("ジャグラー") ? 1 : 2)
      cnt = unit_counts_latest[mn] || 0
      [cat_ord, -cnt, mn]
    end
  end
end
