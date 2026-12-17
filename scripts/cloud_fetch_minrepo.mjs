#!/usr/bin/env node
// Polite, low-load Playwright fetcher for min-repo.com + public X accounts (GitHub Actions cloud runner)
// Target store: マルハン水戸けやき台店 (config.json driven)
// Guardrails:
// - Dynamically discovers ALL machines matching config.json focus_machine_patterns ("ハナハナ" / "ジャグラー")
//   on each min-repo daily report page so newly introduced or replaced machines are captured automatically!
// - Skips min-repo scraping cleanly when the target fetch date is a registered closed day (data/closed_days.json)
// - Fetches ONLY missing (date, machine) pairs in the most recent FETCH_MAX_DAYS operating days (default: 3)
// - Blocks images, fonts, media, stylesheets, and third-party ad/analytics domains on min-repo
// - Waits 5-7 seconds (random jitter, configurable via FETCH_DELAY_MS) between every min-repo page navigation
// - Retries HTTP 500/503/429 at most ONCE after 10 seconds
// - Immediately stops (never bypasses) if CAPTCHA / Turnstile / HTTP 403 appears
// - Optionally fetches latest public posts from configured X accounts (@bugten_maruhan, @nasp_kyk)

import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { createRequire } from "node:module";

const require = createRequire(import.meta.url);

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, "..");
const DATA_DIR = path.join(ROOT, "data");
const DB_PATH = path.join(DATA_DIR, "history.sqlite3");
const LINE_TXT = path.join(DATA_DIR, "line_history.txt");
const CLOSED_DAYS_PATH = path.join(DATA_DIR, "closed_days.json");
const USER_NOTES_PATH = path.join(DATA_DIR, "user_notes.txt");
const CONFIG = JSON.parse(fs.readFileSync(path.join(ROOT, "config.json"), "utf8"));

const STORE_NAME = CONFIG.store_name || "マルハン水戸けやき台店";
const ERA_START = CONFIG.era_start_date || "2026-09-01";
const MINREPO_TAG_URL =
  CONFIG.minrepo_tag_url ||
  "https://min-repo.com/tag/%E3%83%9E%E3%83%AB%E3%83%8F%E3%83%B3%E6%B0%B4%E6%88%B8%E3%81%91%E3%82%84%E3%81%8D%E5%8F%B0%E5%BA%97/";
const FOCUS_PATTERNS =
  Array.isArray(CONFIG.focus_machine_patterns) && CONFIG.focus_machine_patterns.length > 0
    ? CONFIG.focus_machine_patterns
    : ["ハナハナ", "ジャグラー"];
const EXCLUDE_PATTERNS = Array.isArray(CONFIG.focus_exclude_patterns) ? CONFIG.focus_exclude_patterns : [];
const RETIRED_SET = new Set((CONFIG.retired_machines || []).map((m) => normalizeMachineName(m)));
const X_ACCOUNTS = Array.isArray(CONFIG.x_accounts) ? CONFIG.x_accounts : [];
const DOW_JP = ["日", "月", "火", "水", "木", "金", "土"];

function normalizeMachineName(name) {
  return String(name || "")
    .replace(/\u3000/g, " ")
    .replace(/[０-９Ａ-Ｚａ-ｚ]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0xfee0))
    .replace(/Ⅷ/g, "VIII")
    .replace(/Ⅶ/g, "VII")
    .replace(/Ⅵ/g, "VI")
    .replace(/Ⅴ/g, "V")
    .replace(/Ⅳ/g, "IV")
    .replace(/Ⅲ/g, "III")
    .replace(/Ⅱ/g, "II")
    .replace(/Ⅰ/g, "I")
    .replace(/[‐‑‒–—―−]/g, "-")
    .replace(/\s+/g, " ")
    .trim();
}

function isFocusMachine(name) {
  const norm = normalizeMachineName(name);
  if (!norm || RETIRED_SET.has(norm)) return false;
  if (EXCLUDE_PATTERNS.some((ex) => ex && norm.includes(ex))) return false;
  return FOCUS_PATTERNS.some((p) => p && norm.includes(p));
}

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

async function politeDelay() {
  const baseMs = Number(process.env.FETCH_DELAY_MS || 5000);
  const jitter = Math.floor(Math.random() * Math.min(2000, Math.max(500, baseMs * 0.4)));
  const ms = baseMs + jitter;
  console.log(`[cloud_fetch] Polite delay ${(ms / 1000).toFixed(1)}s...`);
  await sleep(ms);
}

function getJstNowParts(now = new Date()) {
  const jstMs = now.getTime() + 9 * 60 * 60 * 1000;
  const d = new Date(jstMs);
  const yyyy = d.getUTCFullYear();
  const mm = String(d.getUTCMonth() + 1).padStart(2, "0");
  const dd = String(d.getUTCDate()).padStart(2, "0");
  const hh = String(d.getUTCHours()).padStart(2, "0");
  const mi = String(d.getUTCMinutes()).padStart(2, "0");
  const ss = String(d.getUTCSeconds()).padStart(2, "0");
  const dow = DOW_JP[d.getUTCDay()];
  return {
    yyyy,
    mm,
    dd,
    hh,
    mi,
    ss,
    dow,
    dateStr: `${yyyy}-${mm}-${dd}`,
    timestamp: `${yyyy}-${mm}-${dd} ${hh}:${mi}:${ss}`,
  };
}

function formatUtcIsoToJst(isoStr) {
  if (!isoStr) return "";
  const dt = new Date(isoStr);
  if (Number.isNaN(dt.getTime())) return "";
  const p = getJstNowParts(dt);
  return `${p.yyyy}-${p.mm}-${p.dd} ${p.hh}:${p.mi}`;
}

function addDays(dateStr, delta) {
  const [y, m, d] = dateStr.split("-").map(Number);
  const dt = new Date(Date.UTC(y, m - 1, d + delta));
  return `${dt.getUTCFullYear()}-${String(dt.getUTCMonth() + 1).padStart(2, "0")}-${String(dt.getUTCDate()).padStart(2, "0")}`;
}

function normalizeTextForDates(text) {
  return String(text || "")
    .replace(/[０-９]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0xfee0))
    .replace(/[／]/g, "/")
    .replace(/[－ー―‐]/g, "-")
    .replace(/[：]/g, ":")
    .replace(/[，、]/g, ",")
    .replace(/\u3000/g, " ");
}

function resolveValidDate(year, month, day, refDateStr) {
  if (!Number.isInteger(month) || !Number.isInteger(day) || month < 1 || month > 12 || day < 1 || day > 31) {
    return null;
  }
  const [refY, refM, refD] = refDateStr.split("-").map(Number);
  const refUtc = Date.UTC(refY, refM - 1, refD);
  let targetYear = year ?? refY;
  if (year === null) {
    const candUtc = Date.UTC(targetYear, month - 1, day);
    const diffDays = (candUtc - refUtc) / 86400000;
    if (diffDays < -180) targetYear += 1;
    else if (diffDays > 180) targetYear -= 1;
  }
  const check = new Date(Date.UTC(targetYear, month - 1, day));
  if (check.getUTCFullYear() !== targetYear || check.getUTCMonth() !== month - 1 || check.getUTCDate() !== day) {
    return null;
  }
  return `${targetYear}-${String(month).padStart(2, "0")}-${String(day).padStart(2, "0")}`;
}

function extractDateTokens(normalizedText, refDateStr) {
  const results = [];
  const usedRanges = [];
  const overlaps = (s, e) => usedRanges.some(([a, b]) => s < b && e > a);

  const fullRe = /(?:^|[^\d])(20\d{2})\s*(?:[-\/.]|年)\s*(\d{1,2})\s*(?:[-\/.]|月)\s*(\d{1,2})日?/g;
  for (const m of normalizedText.matchAll(fullRe)) {
    const fullStr = m[0];
    const leadOffset = /^\d/.test(fullStr) ? 0 : 1;
    const start = (m.index ?? 0) + leadOffset;
    const end = (m.index ?? 0) + fullStr.length;
    if (overlaps(start, end)) continue;
    const date = resolveValidDate(Number(m[1]), Number(m[2]), Number(m[3]), refDateStr);
    if (date) {
      usedRanges.push([start, end]);
      results.push({ date, start, end });
    }
  }

  const shortRe = /(?:^|[^\d\/\-:])(\d{1,2})\s*(?:\/|月)\s*(\d{1,2})(?:日)?(?=$|[^\d\/])/g;
  for (const m of normalizedText.matchAll(shortRe)) {
    const fullStr = m[0];
    const leadOffset = /^\d/.test(fullStr) ? 0 : 1;
    const start = (m.index ?? 0) + leadOffset;
    const end = (m.index ?? 0) + fullStr.length;
    if (overlaps(start, end)) continue;
    const before = normalizedText.slice(Math.max(0, start - 4), start);
    if (/(?:確率|合算|ベル|小役)$/.test(before)) continue;
    const date = resolveValidDate(null, Number(m[1]), Number(m[2]), refDateStr);
    if (date) {
      usedRanges.push([start, end]);
      results.push({ date, start, end });
    }
  }

  return results.sort((a, b) => a.start - b.start);
}

const CLOSED_STRONG_RE =
  /(?:店休日|店休(?!明け|なし|無し|をいただき)|休業日|臨時休業|(?:新台入替|入替|設備点検|大型設備変更|メンテナンス|変更)準備(?:のため|の為|につき)?[^\n。]{0,14}(?:お休み|休業|休み|店休日)|(?:当店|店舗|マルハン水戸けやき台店?|マルハンけやき台店?)(?:は|も)?[^\n。]{0,8}(?:お休み|休業)|お休み(?:となります|とさせていただきます|させていただきます|いたします|します|といたします))/;
const CLOSED_EXCLUDE_RE =
  /(?:店休明け|店休なし|店休無し|店休をいただき|お休みの方|フードコーナー|食堂が?お休み|休まず営業)/;
const OPEN_EVENT_RE = /(?:新装開店|開店予定|リフレッシュオープン|リニューアルオープン|グランドオープン)/;

function detectClosedDaysFromText(rawText, refDateStr, source) {
  if (!rawText) return [];
  let effectiveRef = refDateStr;
  const postedMatch = rawText.match(/^POSTED_AT\s*[:：]\s*(\d{4}-\d{2}-\d{2})/m);
  if (postedMatch) effectiveRef = postedMatch[1];

  const found = [];
  const lines = rawText.split(/\r?\n/);

  for (const line of lines) {
    const cm = line.trim().match(/^CLOSED_DATE\s*[:：]\s*(.+)$/i);
    if (!cm) continue;
    const norm = normalizeTextForDates(cm[1]);
    for (const tok of extractDateTokens(norm, effectiveRef)) {
      found.push({
        date: tok.date,
        reason: `自動検知（${source === "x" ? "参考X" : "公式LINE"}画像）`,
        source,
      });
    }
  }

  for (let li = 0; li < lines.length; li++) {
    const rawLine = lines[li].trim();
    if (!rawLine || /^(?:SOURCE|POSTED_AT|CLOSED_DATE)\s*[:：]/i.test(rawLine)) continue;
    const normLine = normalizeTextForDates(rawLine);
    const clauses = normLine.split(/[。！？!?‼⁉]+/).map((c) => c.trim()).filter(Boolean);

    for (const clause of clauses) {
      if (CLOSED_EXCLUDE_RE.test(clause)) continue;
      if (!CLOSED_STRONG_RE.test(clause)) continue;

      const reason = `自動検知（${source === "x" ? "参考X" : "公式LINE"}: ${clause.slice(0, 48)}）`;
      const tokens = extractDateTokens(clause, effectiveRef).filter((t) => {
        const after = clause.slice(t.end, t.end + 14);
        const before = clause.slice(Math.max(0, t.start - 10), t.start);
        if (OPEN_EVENT_RE.test(after) && !/(?:店休|休業|休み)/.test(before)) return false;
        return true;
      });

      if (tokens.length > 0) {
        for (const t of tokens) found.push({ date: t.date, reason, source });
        continue;
      }
      if (/(?:明後日|あさって)/.test(clause)) {
        found.push({ date: addDays(effectiveRef, 2), reason, source });
        continue;
      }
      if (/(?:明日|あす)/.test(clause)) {
        found.push({ date: addDays(effectiveRef, 1), reason, source });
        continue;
      }
      if (/(?:本日|今日)/.test(clause)) {
        found.push({ date: effectiveRef, reason, source });
        continue;
      }
      for (let pi = li - 1; pi >= Math.max(0, li - 2); pi--) {
        const prevLine = normalizeTextForDates(lines[pi].trim());
        if (!prevLine || /^(?:SOURCE|POSTED_AT|CLOSED_DATE)\s*:/i.test(prevLine)) continue;
        if (OPEN_EVENT_RE.test(prevLine)) break;
        if (/(?:明日|あす)/.test(prevLine)) {
          found.push({ date: addDays(effectiveRef, 1), reason, source });
          break;
        }
        const prevTokens = extractDateTokens(prevLine, effectiveRef);
        for (const t of prevTokens) found.push({ date: t.date, reason, source });
        break;
      }
    }
  }

  const byDate = new Map();
  for (const item of found) {
    if (!byDate.has(item.date)) byDate.set(item.date, item);
  }
  return Array.from(byDate.values()).sort((a, b) => a.date.localeCompare(b.date));
}

function loadClosedDaysData() {
  if (!fs.existsSync(CLOSED_DAYS_PATH)) {
    return { updated_at: null, closed_days: [] };
  }
  try {
    const parsed = JSON.parse(fs.readFileSync(CLOSED_DAYS_PATH, "utf8"));
    const list = Array.isArray(parsed?.closed_days) ? parsed.closed_days : [];
    return { updated_at: parsed?.updated_at || null, closed_days: list };
  } catch (err) {
    console.warn(`[cloud_fetch] Failed to parse ${CLOSED_DAYS_PATH}: ${err.message}`);
    return { updated_at: null, closed_days: [] };
  }
}

function saveClosedDaysData(list) {
  fs.mkdirSync(DATA_DIR, { recursive: true });
  const nowTs = getJstNowParts().timestamp;
  const sorted = [...list].sort((a, b) => String(a.date).localeCompare(String(b.date)));
  const payload = {
    updated_at: nowTs,
    closed_days: sorted,
  };
  fs.writeFileSync(CLOSED_DAYS_PATH, JSON.stringify(payload, null, 2) + "\n", "utf8");
  return payload;
}

function upsertClosedDays(entries) {
  if (!entries || entries.length === 0) return [];
  const data = loadClosedDaysData();
  const byDate = new Map();
  for (const item of data.closed_days) {
    if (item && typeof item.date === "string" && /^\d{4}-\d{2}-\d{2}$/.test(item.date)) {
      byDate.set(item.date, item);
    }
  }

  const nowTs = getJstNowParts().timestamp;
  const changed = [];
  for (const e of entries) {
    if (!e || typeof e.date !== "string" || !/^\d{4}-\d{2}-\d{2}$/.test(e.date)) continue;
    const existing = byDate.get(e.date);
    const nextEntry = {
      date: e.date,
      reason: String(e.reason || "店休日").trim(),
      source: String(e.source || "manual").trim(),
      detected_at: e.detected_at || nowTs,
    };
    if (existing && existing.source === "manual" && nextEntry.source !== "manual") {
      continue;
    }
    byDate.set(e.date, nextEntry);
    changed.push(nextEntry);
  }

  if (changed.length > 0) {
    saveClosedDaysData(Array.from(byDate.values()));
    console.log(`[cloud_fetch] Registered closed day(s): ${changed.map((c) => `${c.date}(${c.source})`).join(", ")}`);
  }
  return changed;
}

function removeClosedDays(dates) {
  if (!dates || dates.length === 0) return [];
  const data = loadClosedDaysData();
  const removeSet = new Set(dates);
  const removed = [];
  const kept = [];
  for (const item of data.closed_days) {
    if (removeSet.has(item?.date)) {
      removed.push(item.date);
    } else {
      kept.push(item);
    }
  }
  if (removed.length > 0) {
    saveClosedDaysData(kept);
    console.log(`[cloud_fetch] Removed closed day(s): ${removed.join(", ")}`);
  }
  return removed;
}

function decodeWorkflowInput(rawVal) {
  const s = String(rawVal || "").trim();
  if (!s) return "";
  let decoded = s;
  if (s.startsWith("b64:")) {
    try {
      decoded = Buffer.from(s.slice(4), "base64").toString("utf8");
    } catch (err) {
      console.warn(`[cloud_fetch] Failed to decode b64 input, falling back to raw text: ${err.message}`);
      decoded = s.slice(4);
    }
  }
  return decoded.replace(/\0/g, "").replace(/\r\n?/g, "\n").trim();
}

function applyClosedDaysInputIfPresent() {
  const raw = decodeWorkflowInput(process.env.CLOSED_DAYS_INPUT);
  if (!raw) return;
  const refDateStr = getJstNowParts().dateStr;

  try {
    const parsed = JSON.parse(raw);
    if (parsed && typeof parsed === "object" && !Array.isArray(parsed) && Array.isArray(parsed.items)) {
      if (parsed.action === "remove") {
        removeClosedDays(parsed.items.map((x) => (typeof x === "string" ? x : x.date)).filter(Boolean));
      } else {
        upsertClosedDays(parsed.items);
      }
      return;
    }
    if (Array.isArray(parsed)) {
      const items = parsed
        .map((x) => (typeof x === "string" ? { date: x, reason: "手動登録", source: "manual" } : x))
        .filter((x) => x && x.date);
      upsertClosedDays(items);
      return;
    }
  } catch {
    // Fallback to plain text date parsing
  }

  const norm = normalizeTextForDates(raw);
  const tokens = extractDateTokens(norm, refDateStr);
  if (tokens.length > 0) {
    upsertClosedDays(tokens.map((t) => ({ date: t.date, reason: "手動登録", source: "manual" })));
  }
}

function getClosedDaysMap() {
  const data = loadClosedDaysData();
  const map = new Map();
  for (const item of data.closed_days) {
    if (item && typeof item.date === "string" && /^\d{4}-\d{2}-\d{2}$/.test(item.date)) {
      map.set(item.date, item);
    }
  }
  return map;
}

function appendUserNoteIfPresent() {
  const raw = decodeWorkflowInput(process.env.USER_NOTE_INPUT);
  if (!raw) return;
  fs.mkdirSync(DATA_DIR, { recursive: true });
  const jst = getJstNowParts();
  let source = "dashboard";
  let body = raw;
  const tagMatch = raw.match(/^\[(dashboard|line|manual)\]\s*([\s\S]+)$/i);
  if (tagMatch) {
    source = tagMatch[1].toLowerCase();
    body = tagMatch[2].trim();
  }
  const singleLine = body.replace(/\s*\n+\s*/g, " ／ ").trim().slice(0, 1000);
  if (!singleLine) return;
  const line = `[${jst.yyyy}-${jst.mm}-${jst.dd} ${jst.hh}:${jst.mi}] [${source}] ${singleLine}\n`;
  fs.appendFileSync(USER_NOTES_PATH, line, "utf8");
  console.log(`[cloud_fetch] Appended user note (${singleLine.length} chars, source=${source}) to ${USER_NOTES_PATH}`);
}

function appendLineInputIfPresent() {
  const raw = decodeWorkflowInput(process.env.LINE_TEXT_INPUT);
  if (!raw) return;
  fs.mkdirSync(DATA_DIR, { recursive: true });
  const jst = getJstNowParts();
  let entry;
  if (/^\d{4}[\/\-\.]\d{1,2}[\/\-\.]\d{1,2}(?:\([^)]*\))?\s*\n\d{1,2}:\d{2}\t/.test(raw)) {
    entry = `\n${raw}\n`;
  } else {
    const escaped = raw.replace(/"/g, '""');
    entry = `\n${jst.yyyy}/${jst.mm}/${jst.dd}(${jst.dow})\n${jst.hh}:${jst.mi}\t${STORE_NAME}\t"${escaped}"\n`;
  }
  fs.appendFileSync(LINE_TXT, entry, "utf8");
  console.log(`[cloud_fetch] Appended LINE input (${raw.length} chars) to ${LINE_TXT}`);

  const detected = detectClosedDaysFromText(raw, jst.dateStr, "line");
  if (detected.length > 0) {
    upsertClosedDays(detected);
  }
}

function detectXAccountMeta(content) {
  const bugtenUrl = content.match(/https?:\/\/(?:x|twitter)\.com\/bugten_maruhan\/status\/(\d+)/i);
  const naspUrl = content.match(/https?:\/\/(?:x|twitter)\.com\/nasp_kyk\/status\/(\d+)/i);
  if (bugtenUrl) {
    return {
      postId: bugtenUrl[1],
      postUrl: `https://x.com/bugten_maruhan/status/${bugtenUrl[1]}`,
      authorName: "ナスノ店長 (@bugten_maruhan)",
      isManager: true,
    };
  }
  if (naspUrl) {
    return {
      postId: naspUrl[1],
      postUrl: `https://x.com/nasp_kyk/status/${naspUrl[1]}`,
      authorName: "ナスP (@nasp_kyk)",
      isManager: false,
    };
  }
  if (/@nasp_kyk|ナスP|仕掛け考察|結果振り返り|ポスト解析/i.test(content)) {
    return {
      postId: undefined,
      postUrl: "https://x.com/nasp_kyk",
      authorName: "ナスP (@nasp_kyk)",
      isManager: false,
    };
  }
  return {
    postId: undefined,
    postUrl: "https://x.com/bugten_maruhan",
    authorName: "ナスノ店長 (@bugten_maruhan)",
    isManager: true,
  };
}

function importXInputIfPresent() {
  const raw = decodeWorkflowInput(process.env.X_TEXT_INPUT);
  if (!raw) return;
  fs.mkdirSync(DATA_DIR, { recursive: true });
  const jst = getJstNowParts();
  let postedAt = `${jst.yyyy}-${jst.mm}-${jst.dd} ${jst.hh}:${jst.mi}`;

  const cleanedLines = [];
  for (const line of raw.split(/\r?\n/)) {
    const m = line.trim().match(/^POSTED_AT\s*[:：]\s*(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2})\s*$/i);
    if (m) {
      postedAt = m[1];
      continue;
    }
    cleanedLines.push(line);
  }
  const content = cleanedLines.join("\n").trim();
  if (!content) return;

  const meta = detectXAccountMeta(content);
  const xJsonPath = path.join(DATA_DIR, "x_posts_input.json");
  const payload = [
    {
      ...(meta.postId ? { post_id: meta.postId } : {}),
      posted_at: postedAt,
      author_name: meta.authorName,
      is_manager: meta.isManager,
      is_urajima: meta.isManager,
      content,
      post_url: meta.postUrl,
    },
  ];
  fs.writeFileSync(xJsonPath, JSON.stringify(payload, null, 2), "utf8");
  const out = execFileSync("ruby", [path.join(ROOT, "scripts", "x_hints.rb"), xJsonPath], { encoding: "utf8" });
  console.log(`[cloud_fetch] Imported X input (${content.length} chars, author=${meta.authorName}, posted_at=${postedAt}): ${out.trim()}`);

  const detected = detectClosedDaysFromText(raw, postedAt.slice(0, 10), "x");
  if (detected.length > 0) {
    upsertClosedDays(detected);
  }
}

function queryJson(sql) {
  if (!fs.existsSync(DB_PATH)) return [];
  try {
    const out = execFileSync("sqlite3", ["-json", DB_PATH, sql], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] }).trim();
    return out ? JSON.parse(out) : [];
  } catch (err) {
    const stderr = err?.stderr ? String(err.stderr) : String(err.message || err);
    if (stderr.includes("no such table")) return [];
    throw err;
  }
}

function looksBlocked(status, title, bodyText) {
  if (status === 403) return true;
  const hay = `${title} ${bodyText.slice(0, 1500)}`.toLowerCase();
  return (
    hay.includes("just a moment") ||
    hay.includes("cf-turnstile") ||
    hay.includes("verify you are human") ||
    hay.includes("recaptcha") ||
    hay.includes("access denied")
  );
}

async function safeGoto(page, url, referer = undefined) {
  for (let attempt = 1; attempt <= 2; attempt++) {
    try {
      const resp = await page.goto(url, {
        waitUntil: "domcontentloaded",
        timeout: 30000,
        referer,
      });
      const status = resp ? resp.status() : 0;
      const title = await page.title().catch(() => "");
      const bodyText = await page.evaluate(() => document.body?.innerText?.slice(0, 1200) || "").catch(() => "");

      if (looksBlocked(status, title, bodyText)) {
        return { status, blocked: true, title };
      }
      if (status === 200) {
        if (bodyText.trim().length < 100 && attempt === 1) {
          console.warn(`[cloud_fetch] Empty/short HTTP 200 (body=${bodyText.trim().length} chars) on ${url}; waiting 8s for 1 gentle retry...`);
          await sleep(8000);
          continue;
        }
        return { status: 200, blocked: false, title, bodyLen: bodyText.trim().length };
      }
      if ([500, 502, 503, 504, 429].includes(status) && attempt === 1) {
        console.warn(`[cloud_fetch] HTTP ${status} on ${url}; waiting 10s for 1 gentle retry...`);
        await sleep(10000);
        continue;
      }
      return { status, blocked: false, title };
    } catch (err) {
      if (attempt === 1) {
        console.warn(`[cloud_fetch] Nav error on ${url}: ${err.message}; waiting 10s for 1 retry...`);
        await sleep(10000);
      } else {
        return { status: 0, blocked: false, error: err.message };
      }
    }
  }
  return { status: 0, blocked: false };
}

async function extractUnitRows(page, dateStr, machineName) {
  return page.evaluate(
    ({ dateStr, machineName }) => {
      const tables = Array.from(document.querySelectorAll("table"));
      const unitTbl = tables.find((t) => {
        const txt = t.innerText || "";
        return txt.includes("台番") && txt.includes("差枚") && txt.includes("G数");
      });
      if (!unitTbl) return [];
      const trs = Array.from(unitTbl.querySelectorAll("tr"));
      if (trs.length < 2) return [];

      const headers = Array.from(trs[0].querySelectorAll("th,td")).map((c) => c.innerText.replace(/\s+/g, " ").trim());
      const findIdx = (pred, fallback = -1) => {
        const i = headers.findIndex(pred);
        return i >= 0 ? i : fallback;
      };
      const idxUnit = findIdx((h) => h.includes("台番"), 0);
      const idxDiff = findIdx((h) => h.includes("差枚"), 1);
      const idxGames = findIdx((h) => h.includes("G数"), 2);
      const idxRate = findIdx((h) => h.includes("出率"));
      const idxBB = findIdx((h) => h === "BB" || (h.includes("BB") && !h.includes("確率")));
      const idxRB = findIdx((h) => h === "RB" || (h.includes("RB") && !h.includes("確率")));
      const idxGassan = findIdx((h) => h.includes("合成") || h.includes("合算"));
      const idxBBR = findIdx((h) => h.includes("BB確率"));
      const idxRBR = findIdx((h) => h.includes("RB確率"));

      const rows = [];
      for (let r = 1; r < trs.length; r++) {
        const cells = Array.from(trs[r].querySelectorAll("th,td")).map((c) => c.innerText.replace(/\s+/g, " ").trim());
        if (cells.length <= Math.max(idxUnit, idxDiff, idxGames)) continue;
        const unitRaw = (cells[idxUnit] || "").replace(/[,\s]/g, "");
        if (!/^\d+$/.test(unitRaw)) continue;
        const unitNo = Number(unitRaw);
        if (unitNo <= 0) continue;

        rows.push({
          date: dateStr,
          machine: machineName,
          unit: unitNo,
          diff: cells[idxDiff] || "0",
          games: cells[idxGames] || "0",
          rate: idxRate >= 0 ? cells[idxRate] || "-" : "-",
          bb: idxBB >= 0 ? cells[idxBB] || "0" : "0",
          rb: idxRB >= 0 ? cells[idxRB] || "0" : "0",
          gassan: idxGassan >= 0 ? cells[idxGassan] || "-" : "-",
          bb_rate: idxBBR >= 0 ? cells[idxBBR] || "-" : "-",
          rb_rate: idxRBR >= 0 ? cells[idxRBR] || "-" : "-",
        });
      }
      return rows;
    },
    { dateStr, machineName }
  );
}

// Polite public X scraper for configured accounts (@bugten_maruhan, @nasp_kyk)
// Reads only publicly visible profile tweets without attempting login or bypassing gates.
async function fetchPublicXAccounts(browser) {
  if (process.env.FETCH_X_PUBLIC === "0" || X_ACCOUNTS.length === 0) return;

  const ctx = await browser.newContext({
    locale: "ja-JP",
    timezoneId: "Asia/Tokyo",
    userAgent:
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
  });
  const xPage = await ctx.newPage();
  await xPage.route("**/*", (route) => {
    const type = route.request().resourceType();
    if (["image", "media", "font"].includes(type)) return route.abort();
    return route.continue();
  });

  const collectedPosts = [];
  try {
    for (const acc of X_ACCOUNTS) {
      const url = acc.url || `https://x.com/${String(acc.username || acc.handle || "").replace(/^@/, "")}`;
      const uname = String(acc.username || acc.handle || "").replace(/^@/, "").toLowerCase();
      console.log(`[cloud_fetch:x] Visiting public X profile ${acc.handle} (${url})...`);
      try {
        await xPage.goto(url, { waitUntil: "domcontentloaded", timeout: 25000 });
        await xPage.waitForSelector('article[data-testid="tweet"]', { timeout: 12000 }).catch(() => null);
        await sleep(2000);

        const items = await xPage.evaluate((targetUser) => {
          const articles = Array.from(document.querySelectorAll('article[data-testid="tweet"]')).slice(0, 6);
          return articles
            .map((art) => {
              const timeEl = art.querySelector("time");
              const timeLink = timeEl ? timeEl.closest("a") : null;
              const href = timeLink ? timeLink.getAttribute("href") || "" : "";
              const m = href.match(/\/([^/]+)\/status\/(\d+)/i);
              if (!m) return null;
              if (targetUser && m[1].toLowerCase() !== targetUser) return null;
              const textEl = art.querySelector('[data-testid="tweetText"]');
              const text = textEl ? textEl.innerText.trim() : "";
              const hasShowMore = Boolean(art.querySelector('[data-testid="tweet-text-show-more-link"]'));
              return {
                post_id: m[2],
                post_url: `https://x.com/${m[1]}/status/${m[2]}`,
                iso_time: timeEl ? timeEl.getAttribute("datetime") || "" : "",
                content: text,
                truncated: hasShowMore,
              };
            })
            .filter(Boolean);
        }, uname);

        console.log(`[cloud_fetch:x] ${acc.handle}: found ${items.length} public post(s).`);

        // For truncated ("Show more") posts, visit the individual status page politely to get full text
        for (const item of items) {
          let fullContent = item.content;
          if (item.truncated && item.post_url) {
            await sleep(2500);
            try {
              await xPage.goto(item.post_url, { waitUntil: "domcontentloaded", timeout: 20000 });
              await xPage.waitForSelector('[data-testid="tweetText"]', { timeout: 8000 }).catch(() => null);
              const full = await xPage.evaluate(() => {
                const el = document.querySelector('article[data-testid="tweet"] [data-testid="tweetText"]');
                return el ? el.innerText.trim() : "";
              });
              if (full && full.length > fullContent.length) fullContent = full;
            } catch {
              // Keep preview text cleanly
            }
          }
          if (!fullContent) continue;
          const postedAt = formatUtcIsoToJst(item.iso_time) || getJstNowParts().timestamp.slice(0, 16);
          const isManager = acc.role === "manager";
          collectedPosts.push({
            post_id: item.post_id,
            posted_at: postedAt,
            author_name: acc.label || acc.handle,
            is_manager: isManager,
            is_urajima: isManager,
            content: fullContent,
            post_url: item.post_url,
          });

          if (isManager) {
            const detClosed = detectClosedDaysFromText(fullContent, postedAt.slice(0, 10), "x");
            if (detClosed.length > 0) upsertClosedDays(detClosed);
          }
        }
      } catch (err) {
        console.warn(`[cloud_fetch:x] Could not fetch ${acc.handle} cleanly: ${err.message}`);
      }
      await sleep(2000);
    }

    if (collectedPosts.length > 0) {
      const xJsonPath = path.join(DATA_DIR, "x_posts_input.json");
      fs.writeFileSync(xJsonPath, JSON.stringify(collectedPosts, null, 2), "utf8");
      const out = execFileSync("ruby", [path.join(ROOT, "scripts", "x_hints.rb"), xJsonPath], { encoding: "utf8" });
      console.log(`[cloud_fetch:x] Imported ${collectedPosts.length} X post(s): ${out.trim()}`);
    }
  } finally {
    await ctx.close();
  }
}

async function main() {
  appendLineInputIfPresent();
  importXInputIfPresent();
  applyClosedDaysInputIfPresent();
  appendUserNoteIfPresent();

  const fetchMode = (process.env.FETCH_MODE || "update").trim();
  if (fetchMode === "closed_day_only" || fetchMode === "save_note") {
    console.log(`[cloud_fetch] Mode is ${fetchMode}; metadata updated. Skipping min-repo scraping cleanly.`);
    return;
  }

  const jstToday = getJstNowParts().dateStr;
  const targetFetchDate = (process.env.FETCH_TARGET_DATE || addDays(jstToday, -1)).trim();
  const closedDaysMap = getClosedDaysMap();
  const maxDays = Math.max(1, Number(process.env.FETCH_MAX_DAYS || 3));

  const launchOpts = { headless: true };
  if (process.env.CHROME_EXECUTABLE_PATH && fs.existsSync(process.env.CHROME_EXECUTABLE_PATH)) {
    launchOpts.executablePath = process.env.CHROME_EXECUTABLE_PATH;
  }
  const { chromium } = require(process.env.PLAYWRIGHT_MODULE || "playwright");
  const browser = await chromium.launch(launchOpts);

  try {
    // 1. Optionally fetch public X posts (@bugten_maruhan / @nasp_kyk) first (also auto-detects closed days!)
    await fetchPublicXAccounts(browser);

    // Re-read closed days in case X post just announced a closed day
    const updatedClosedMap = getClosedDaysMap();
    if (updatedClosedMap.has(targetFetchDate) && process.env.FORCE_MINREPO_FETCH !== "1") {
      // Find the most recent non-closed operating day before targetFetchDate
      let prevOpDate = addDays(targetFetchDate, -1);
      for (let i = 0; i < 14; i++) {
        if (!updatedClosedMap.has(prevOpDate)) break;
        prevOpDate = addDays(prevOpDate, -1);
      }
      const prevUnits = queryJson(`SELECT COUNT(*) AS cnt FROM unit_daily_results WHERE date = '${prevOpDate}';`);
      const hasPrevUnits = prevUnits.length > 0 && Number(prevUnits[0].cnt) > 0;
      if (hasPrevUnits) {
        const info = updatedClosedMap.get(targetFetchDate);
        console.log(
          `[cloud_fetch] 取得対象日 ${targetFetchDate} は登録済みの店休日（${info.reason || "店休日"}）であり、直前営業日 ${prevOpDate} の台番データも取得済みのためスキップします（正常終了）。`
        );
        return;
      }
      console.log(
        `[cloud_fetch] ${targetFetchDate} は店休日ですが、直前営業日 ${prevOpDate} の台番データが未取得のため直近営業日の補完取得を実行します。`
      );
    }

    const context = await browser.newContext({
      locale: "ja-JP",
      timezoneId: "Asia/Tokyo",
      userAgent:
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    });
    const page = await context.newPage();

    await page.route("**/*", (route) => {
      const req = route.request();
      const url = req.url();
      const type = req.resourceType();
      if (!url.startsWith("https://min-repo.com/")) {
        return route.abort();
      }
      if (["image", "media", "font", "stylesheet"].includes(type)) {
        return route.abort();
      }
      return route.continue();
    });

    console.log(`[cloud_fetch] Visiting min-repo tag page for ${STORE_NAME} (polite mode)...`);
    const tagRes = await safeGoto(page, MINREPO_TAG_URL);
    if (tagRes.blocked) {
      console.warn(`[cloud_fetch] BLOCKED/CAPTCHA on tag page (HTTP ${tagRes.status}); stopping cleanly without bypass.`);
      await context.close();
      return;
    }
    if (tagRes.status === 200) {
      const tagHtml = await page.content();
      if (tagHtml.includes("総差枚")) {
        const htmlPath = path.join(DATA_DIR, "minrepo_latest.html");
        fs.writeFileSync(htmlPath, tagHtml, "utf8");
        const out = execFileSync("ruby", [path.join(ROOT, "scripts", "fetch_minrepo.rb"), htmlPath], { encoding: "utf8" });
        console.log(out.trim());
      } else {
        console.warn(`[cloud_fetch] Tag page HTTP 200 but missing expected marker '総差枚' (html_bytes=${tagHtml.length}).`);
      }
    } else {
      console.warn(`[cloud_fetch] Tag page returned HTTP ${tagRes.status}; continuing with existing DB.`);
    }

    // Ensure unit_daily_results table exists before querying
    execFileSync("ruby", [path.join(ROOT, "scripts", "import_units.rb"), path.join(DATA_DIR, "__nonexistent__.json")], {
      encoding: "utf8",
    });

    const recentDays = queryJson(`
      SELECT date, report_url
      FROM daily_results
      WHERE date >= '${ERA_START}' AND report_url IS NOT NULL AND report_url != ''
      ORDER BY date DESC
      LIMIT ${maxDays};
    `);
    const existing = new Map();
    for (const r of queryJson(
      `SELECT date, machine_name, COUNT(*) AS cnt FROM unit_daily_results WHERE date >= '${ERA_START}' GROUP BY date, machine_name;`
    )) {
      existing.set(`${r.date}|${r.machine_name}`, Number(r.cnt));
    }

    const collected = [];
    let stoppedByBlock = false;

    for (const day of recentDays) {
      if (stoppedByBlock) break;
      if (updatedClosedMap.has(day.date)) {
        console.log(`[cloud_fetch] ${day.date}: registered closed day (skipping cleanly).`);
        continue;
      }

      await politeDelay();
      console.log(`[cloud_fetch] Visiting report page for ${day.date}: ${day.report_url}`);
      const repRes = await safeGoto(page, day.report_url, MINREPO_TAG_URL);
      if (repRes.blocked) {
        console.warn(`[cloud_fetch] BLOCKED/CAPTCHA on report ${day.report_url}; stopping cleanly.`);
        break;
      }
      if (repRes.status !== 200) {
        console.warn(`[cloud_fetch] Report page ${day.report_url} returned HTTP ${repRes.status}; skipping day.`);
        continue;
      }

      const rawLinks = await page.evaluate(() => {
        return Array.from(document.querySelectorAll('a[href*="kishu="]')).map((a) => ({
          text: (a.innerText || "").trim(),
          href: a.href,
        }));
      });

      // Dynamically discover ALL machines matching focus_machine_patterns (ハナハナ / ジャグラー)
      const discovered = [];
      const seenNorm = new Set();
      for (const lk of rawLinks) {
        let decodedQ = "";
        try {
          const u = new URL(lk.href);
          decodedQ = u.searchParams.get("kishu") || "";
        } catch {
          decodedQ = lk.text;
        }
        const rawName = decodedQ || lk.text;
        const normName = normalizeMachineName(rawName);
        if (!isFocusMachine(normName)) continue;
        if (seenNorm.has(normName)) continue;
        seenNorm.add(normName);
        discovered.push({ rawName, normName, href: lk.href });
      }

      console.log(
        `[cloud_fetch] ${day.date}: discovered ${discovered.length} focus machines -> [${discovered.map((d) => d.normName).join(", ")}]`
      );

      const missingMachines = discovered.filter((d) => (existing.get(`${day.date}|${d.normName}`) || 0) < 1);
      if (missingMachines.length === 0) {
        console.log(`[cloud_fetch] ${day.date}: all ${discovered.length} focus machines already in DB (skipping).`);
        continue;
      }

      for (const fm of missingMachines) {
        await politeDelay();
        console.log(`[cloud_fetch] Fetching ${day.date} / ${fm.normName} ...`);
        const mRes = await safeGoto(page, fm.href, day.report_url);
        if (mRes.blocked) {
          console.warn(`[cloud_fetch] BLOCKED/CAPTCHA on ${fm.normName}; stopping cleanly.`);
          stoppedByBlock = true;
          break;
        }
        if (mRes.status !== 200) {
          console.warn(`[cloud_fetch] HTTP ${mRes.status} on ${day.date} / ${fm.normName} (skipping gracefully).`);
          continue;
        }
        const rows = await extractUnitRows(page, day.date, fm.normName);
        if (rows.length === 0) {
          console.warn(`[cloud_fetch] No unit table found for ${day.date} / ${fm.normName}`);
        } else {
          console.log(`[cloud_fetch] Parsed ${rows.length} units for ${day.date} / ${fm.normName}`);
          collected.push(...rows);
        }
      }
    }

    await context.close();

    if (collected.length === 0) {
      console.log("[cloud_fetch] No new per-unit rows imported.");
    } else {
      const inputPath = path.join(DATA_DIR, "unit_data_input.json");
      fs.writeFileSync(inputPath, JSON.stringify({ rows: collected }, null, 2), "utf8");
      const out = execFileSync("ruby", [path.join(ROOT, "scripts", "import_units.rb"), inputPath], { encoding: "utf8" });
      console.log(out.trim());
    }
  } finally {
    await browser.close();
  }
}

main().catch((err) => {
  console.error("[cloud_fetch] Fatal error:", err);
  process.exit(0); // Never fail the whole daily workflow if external sources are temporarily unavailable
});
