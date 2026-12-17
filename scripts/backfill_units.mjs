#!/usr/bin/env node
// Resumable, polite historical backfill fetcher for min-repo.com per-unit data
// Target: マルハン水戸けやき台店 (config.json driven, all machines matching ハナハナ / ジャグラー)
// Features:
// - Uses existing daily_results.report_url rows from DATE_FROM..DATE_TO
// - Skips dates that already have complete unit_daily_results rows (resumable across runs!)
// - Auto-probes min-repo's single-page all-units view (?kishu=all / 全台データ一覧) on first day:
//     * If it includes 機種 + 台番 + 差枚 + G数 + BB + RB, uses 1 request/day (10x gentler on min-repo!)
//     * Otherwise falls back cleanly to per-machine ?kishu= links discovered on each report page
// - Checkpoints to SQLite via scripts/import_units.rb every CHECKPOINT_DAYS days (default 5)
// - Respects TIME_BUDGET_MIN (default 22 min) so every Actions run finishes & commits cleanly
// - Stops immediately without bypassing on HTTP 403 / CAPTCHA / Turnstile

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
const CONFIG = JSON.parse(fs.readFileSync(path.join(ROOT, "config.json"), "utf8"));

const MINREPO_TAG_URL =
  CONFIG.minrepo_tag_url ||
  "https://min-repo.com/tag/%E3%83%9E%E3%83%AB%E3%83%8F%E3%83%B3%E6%B0%B4%E6%88%B8%E3%81%91%E3%82%84%E3%81%8D%E5%8F%B0%E5%BA%97/";
const FOCUS_PATTERNS =
  Array.isArray(CONFIG.focus_machine_patterns) && CONFIG.focus_machine_patterns.length > 0
    ? CONFIG.focus_machine_patterns
    : ["ハナハナ", "ジャグラー"];
const EXCLUDE_PATTERNS = Array.isArray(CONFIG.focus_exclude_patterns) ? CONFIG.focus_exclude_patterns : [];
const RETIRED_SET = new Set((CONFIG.retired_machines || []).map((m) => normalizeMachineName(m)));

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

async function politeDelay(baseMs) {
  const jitter = Math.floor(Math.random() * Math.min(1800, Math.max(400, baseMs * 0.35)));
  const ms = baseMs + jitter;
  await sleep(ms);
}

function queryJson(sql) {
  if (!fs.existsSync(DB_PATH)) return [];
  try {
    const out = execFileSync("sqlite3", ["-json", DB_PATH, sql], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
    }).trim();
    return out ? JSON.parse(out) : [];
  } catch (err) {
    const stderr = err?.stderr ? String(err.stderr) : String(err.message || err);
    if (stderr.includes("no such table")) return [];
    throw err;
  }
}

function flushCheckpoint(rows) {
  if (!rows.length) return;
  const inputPath = path.join(DATA_DIR, "unit_data_input.json");
  fs.writeFileSync(inputPath, JSON.stringify({ rows }, null, 2), "utf8");
  const out = execFileSync("ruby", [path.join(ROOT, "scripts", "import_units.rb"), inputPath], {
    encoding: "utf8",
  });
  let summary = out.trim();
  try {
    const parsed = JSON.parse(summary);
    console.log(
      `[backfill] Checkpoint committed: imported=${parsed.imported_rows} db_total=${parsed.db_total_unit_rows} distinct_dates=${parsed.db_distinct_dates} unmapped=${JSON.stringify(parsed.unmapped_machines || [])}`
    );
  } catch {
    console.log(`[backfill] Checkpoint committed: ${summary.slice(0, 300)}`);
  }
  rows.length = 0;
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
  for (let attempt = 1; attempt <= 3; attempt++) {
    try {
      const resp = await page.goto(url, {
        waitUntil: "domcontentloaded",
        timeout: 30000,
        referer,
      });
      const status = resp ? resp.status() : 0;
      const title = await page.title().catch(() => "");
      const bodyText = await page
        .evaluate(() => document.body?.innerText?.slice(0, 1500) || "")
        .catch(() => "");

      if (looksBlocked(status, title, bodyText)) {
        return { status, blocked: true, title };
      }
      if (status === 200) {
        const bodyLen = bodyText.trim().length;
        if (bodyLen < 100) {
          if (attempt === 1) {
            const hdrs = resp ? resp.headers() : {};
            const diag = {
              server: hdrs["server"] || "",
              "content-length": hdrs["content-length"] || "",
              "content-type": hdrs["content-type"] || "",
              "x-cache": hdrs["x-cache"] || "",
              "cf-ray": hdrs["cf-ray"] || "",
            };
            console.warn(`[backfill] Empty/short HTTP 200 (${bodyLen} chars) on ${url} headers=${JSON.stringify(diag)}; waiting 8s (retry 1/2)...`);
          } else if (attempt < 3) {
            const waitSec = attempt * 8;
            console.warn(`[backfill] Empty/short HTTP 200 (${bodyLen} chars) on ${url}; waiting ${waitSec}s (retry ${attempt}/2)...`);
          }
          if (attempt < 3) {
            await sleep(attempt * 8 * 1000);
            continue;
          }
          return { status: 200, blocked: false, empty200: true, title, bodyLen };
        }
        return { status: 200, blocked: false, empty200: false, title, bodyLen };
      }
      if ([500, 502, 503, 504, 429].includes(status) && attempt < 3) {
        const waitSec = status === 429 ? attempt * 20 : attempt * 10;
        console.warn(`[backfill] HTTP ${status} on ${url}; waiting ${waitSec}s (retry ${attempt}/2)...`);
        await sleep(waitSec * 1000);
        continue;
      }
      return { status, blocked: false, empty200: false, title };
    } catch (err) {
      if (attempt < 3) {
        const waitSec = attempt * 8;
        console.warn(`[backfill] Nav error on ${url}: ${err.message}; waiting ${waitSec}s (retry ${attempt}/2)...`);
        await sleep(waitSec * 1000);
      } else {
        return { status: 0, blocked: false, empty200: false, error: err.message };
      }
    }
  }
  return { status: 0, blocked: false, empty200: false };
}

async function extractUnitRowsForMachine(page, dateStr, machineName) {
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
          unit_no: unitNo,
          diff: cells[idxDiff] || "0",
          games: cells[idxGames] || "0",
          payout_rate: idxRate >= 0 ? cells[idxRate] || "" : "",
          bb: idxBB >= 0 ? cells[idxBB] || "0" : "0",
          rb: idxRB >= 0 ? cells[idxRB] || "0" : "0",
          gassan: idxGassan >= 0 ? cells[idxGassan] || "" : "",
          bb_prob: idxBBR >= 0 ? cells[idxBBR] || "" : "",
          rb_prob: idxRBR >= 0 ? cells[idxRBR] || "" : "",
        });
      }
      return rows;
    },
    { dateStr, machineName }
  );
}

async function extractAllUnitsTable(page, dateStr) {
  return page.evaluate((dateStr) => {
    const tables = Array.from(document.querySelectorAll("table"));
    const unitTbl = tables.find((t) => {
      const txt = t.innerText || "";
      return txt.includes("機種") && txt.includes("台番") && txt.includes("差枚") && txt.includes("G数");
    });
    if (!unitTbl) return { ok: false, headers: [], rows: [] };

    const trs = Array.from(unitTbl.querySelectorAll("tr"));
    if (trs.length < 2) return { ok: false, headers: [], rows: [] };

    const headers = Array.from(trs[0].querySelectorAll("th,td")).map((c) => c.innerText.replace(/\s+/g, " ").trim());
    const findIdx = (pred, fallback = -1) => {
      const i = headers.findIndex(pred);
      return i >= 0 ? i : fallback;
    };
    const idxMachine = findIdx((h) => h.includes("機種"));
    const idxUnit = findIdx((h) => h.includes("台番"));
    const idxDiff = findIdx((h) => h.includes("差枚"));
    const idxGames = findIdx((h) => h.includes("G数"));
    const idxRate = findIdx((h) => h.includes("出率"));
    const idxBB = findIdx((h) => h === "BB" || (h.includes("BB") && !h.includes("確率")));
    const idxRB = findIdx((h) => h === "RB" || (h.includes("RB") && !h.includes("確率")));
    const idxGassan = findIdx((h) => h.includes("合成") || h.includes("合算"));
    const idxBBR = findIdx((h) => h.includes("BB確率"));
    const idxRBR = findIdx((h) => h.includes("RB確率"));

    // Must have BB and RB columns for accurate koyaku reverse-calc & REG analysis!
    const hasBonusCols = idxMachine >= 0 && idxUnit >= 0 && idxDiff >= 0 && idxGames >= 0 && idxBB >= 0 && idxRB >= 0;
    if (!hasBonusCols) {
      return { ok: false, headers, rows: [] };
    }

    const rows = [];
    for (let r = 1; r < trs.length; r++) {
      const cells = Array.from(trs[r].querySelectorAll("th,td")).map((c) => c.innerText.replace(/\s+/g, " ").trim());
      if (cells.length <= Math.max(idxMachine, idxUnit, idxDiff, idxGames, idxBB, idxRB)) continue;
      const unitRaw = (cells[idxUnit] || "").replace(/[,\s]/g, "");
      if (!/^\d+$/.test(unitRaw)) continue;
      const unitNo = Number(unitRaw);
      if (unitNo <= 0) continue;
      const mName = cells[idxMachine] || "";
      if (!mName) continue;

      rows.push({
        date: dateStr,
        machine: mName,
        unit_no: unitNo,
        diff: cells[idxDiff] || "0",
        games: cells[idxGames] || "0",
        payout_rate: idxRate >= 0 ? cells[idxRate] || "" : "",
        bb: cells[idxBB] || "0",
        rb: cells[idxRB] || "0",
        gassan: idxGassan >= 0 ? cells[idxGassan] || "" : "",
        bb_prob: idxBBR >= 0 ? cells[idxBBR] || "" : "",
        rb_prob: idxRBR >= 0 ? cells[idxRBR] || "" : "",
      });
    }
    return { ok: rows.length > 0, headers, rows };
  }, dateStr);
}

async function main() {
  const dateFrom = (process.env.DATE_FROM || "2025-12-01").trim();
  const dateTo = (process.env.DATE_TO || "2099-12-31").trim();
  const maxDays = Math.max(1, Number(process.env.MAX_DAYS_PER_RUN || 90));
  const delayMs = Math.max(1500, Number(process.env.FETCH_DELAY_MS || 2500));
  const checkpointEvery = Math.max(1, Number(process.env.CHECKPOINT_DAYS || 5));
  const timeBudgetMin = Math.max(3, Number(process.env.TIME_BUDGET_MIN || 28));
  const forcePerMachine = process.env.PROBE_ALL_UNITS !== "1";
  const deadlineMs = Date.now() + timeBudgetMin * 60 * 1000;

  // Ensure unit_daily_results table exists
  execFileSync("ruby", [path.join(ROOT, "scripts", "import_units.rb"), path.join(DATA_DIR, "__nonexistent__.json")], {
    encoding: "utf8",
  });

  const allDays = queryJson(`
    SELECT date, report_url
    FROM daily_results
    WHERE date >= '${dateFrom}' AND date <= '${dateTo}'
      AND report_url IS NOT NULL AND report_url != ''
    ORDER BY date DESC;
  `);

  // Find dates that already have unit_daily_results rows
  const existingByDate = new Map();
  for (const r of queryJson(
    `SELECT date, COUNT(DISTINCT machine_name) AS m_cnt, COUNT(*) AS u_cnt FROM unit_daily_results WHERE date >= '${dateFrom}' AND date <= '${dateTo}' GROUP BY date;`
  )) {
    existingByDate.set(r.date, { m_cnt: Number(r.m_cnt), u_cnt: Number(r.u_cnt) });
  }

  const missingDays = allDays.filter((d) => {
    const ex = existingByDate.get(d.date);
    return !ex || ex.u_cnt < 10;
  });

  console.log(
    `[backfill] Range ${dateFrom}..${dateTo}: total_days=${allDays.length}, already_done=${allDays.length - missingDays.length}, missing=${missingDays.length}, max_this_run=${maxDays}, delay=${delayMs}ms, time_budget=${timeBudgetMin}m`
  );

  if (missingDays.length === 0) {
    console.log("[backfill] All operating days in range are already backfilled! Nothing to fetch.");
    return;
  }

  const targetDays = missingDays.slice(0, maxDays);

  const launchOpts = { headless: true };
  if (process.env.CHROME_EXECUTABLE_PATH && fs.existsSync(process.env.CHROME_EXECUTABLE_PATH)) {
    launchOpts.executablePath = process.env.CHROME_EXECUTABLE_PATH;
  }
  const { chromium } = require(process.env.PLAYWRIGHT_MODULE || "playwright");
  const browser = await chromium.launch(launchOpts);

  const collected = [];
  let allUnitsSuffix = null;
  let daysCompletedThisRun = 0;
  let daysFailedThisRun = 0;
  let stoppedReason = "completed";

  try {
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
      if (!url.startsWith("https://min-repo.com/")) return route.abort();
      if (["image", "media", "font", "stylesheet"].includes(type)) return route.abort();
      return route.continue();
    });

    // Warmup visit on hall tag page (matches normal browsing & cloud_fetch_minrepo.mjs)
    let consecutiveEmpty200 = 0;
    console.log(`[backfill] Warmup visiting hall tag page: ${MINREPO_TAG_URL}`);
    const warmRes = await safeGoto(page, MINREPO_TAG_URL);
    if (warmRes.blocked) {
      stoppedReason = `blocked_warmup_http_${warmRes.status}`;
      console.warn(`[backfill] BLOCKED/CAPTCHA on warmup tag page (HTTP ${warmRes.status}); stopping cleanly.`);
      return;
    }
    if (warmRes.empty200) {
      consecutiveEmpty200 += 1;
      console.warn(`[backfill] Warmup tag page returned empty HTTP 200 (consecutiveEmpty200=${consecutiveEmpty200}).`);
    } else if (warmRes.status === 200) {
      console.log(`[backfill] Warmup OK (bodyLen=${warmRes.bodyLen}, title=${warmRes.title.slice(0, 60)})`);
    }

    // Step 1: Optional probe of all-units single-page URL pattern (skipped by default since ?kishu=all lacks BB/RB)
    if (!forcePerMachine && targetDays.length > 0) {
      const probeDay = targetDays[0];
      console.log(`[backfill:probe] Inspecting report page ${probeDay.report_url} for single-page all-units link...`);
      const pRes = await safeGoto(page, probeDay.report_url, MINREPO_TAG_URL);
      if (pRes.blocked) {
        console.warn(`[backfill:probe] BLOCKED on probe page (HTTP ${pRes.status}); stopping cleanly.`);
        return;
      }
      if (pRes.status === 200 && !pRes.empty200) {
        const navLinks = await page.evaluate(() => {
          return Array.from(document.querySelectorAll("a[href]"))
            .map((a) => ({ text: (a.innerText || "").replace(/\s+/g, " ").trim(), href: a.href }))
            .filter((x) => x.text.includes("全台") || x.text.includes("台番順") || x.href.includes("kishu=all"));
        });
        console.log(`[backfill:probe] Found candidate all-units links: ${JSON.stringify(navLinks.slice(0, 6))}`);

        const cand =
          navLinks.find((x) => x.href.includes("kishu=all")) ||
          navLinks.find((x) => x.text.includes("台番順")) ||
          navLinks.find((x) => x.text.includes("全台データ一覧"));

        if (cand && cand.href.startsWith(probeDay.report_url.replace(/\/?$/, "/"))) {
          await politeDelay(delayMs);
          console.log(`[backfill:probe] Testing candidate all-units URL: ${cand.href}`);
          const aRes = await safeGoto(page, cand.href, probeDay.report_url);
          if (aRes.status === 200 && !aRes.blocked && !aRes.empty200) {
            const parsed = await extractAllUnitsTable(page, probeDay.date);
            console.log(
              `[backfill:probe] All-units table check: ok=${parsed.ok}, total_rows=${parsed.rows.length}, headers=${JSON.stringify(parsed.headers)}`
            );
            if (parsed.ok) {
              const focusRows = parsed.rows
                .map((r) => ({ ...r, machine: normalizeMachineName(r.machine) }))
                .filter((r) => isFocusMachine(r.machine));
              const mSet = Array.from(new Set(focusRows.map((r) => r.machine)));
              console.log(
                `[backfill:probe] SINGLE-PAGE MODE ENABLED! ${probeDay.date} yielded ${focusRows.length} focus rows across ${mSet.length} machines: [${mSet.join(", ")}]`
              );
              if (focusRows.length > 0) {
                // Extract the query suffix (e.g. "?kishu=all")
                const u = new URL(cand.href);
                allUnitsSuffix = u.search || "?kishu=all";
                collected.push(...focusRows);
                daysCompletedThisRun += 1;
              }
            }
          }
        }
      }
    }

    const startIdx = allUnitsSuffix ? 1 : 0;

    if (allUnitsSuffix) {
      // FAST & POLITE SINGLE-PAGE MODE (1 HTTP request per day!)
      console.log(`[backfill] Running in SINGLE-PAGE mode using suffix '${allUnitsSuffix}' (${targetDays.length - startIdx} day(s) remaining this run)...`);
      for (let i = startIdx; i < targetDays.length; i++) {
        if (Date.now() >= deadlineMs) {
          stoppedReason = "time_budget";
          console.log(`[backfill] Reached ${timeBudgetMin}m time budget cleanly after ${daysCompletedThisRun} day(s).`);
          break;
        }
        const day = targetDays[i];
        const base = day.report_url.replace(/\/?$/, "/");
        const url = `${base}${allUnitsSuffix}`;
        await politeDelay(delayMs);

        const res = await safeGoto(page, url, base);
        if (res.blocked) {
          stoppedReason = `blocked_http_${res.status}`;
          console.warn(`[backfill] BLOCKED/CAPTCHA on ${day.date} (${url}); stopping cleanly.`);
          break;
        }
        if (res.empty200) {
          consecutiveEmpty200 += 1;
          daysFailedThisRun += 1;
          if (consecutiveEmpty200 >= 3) {
            stoppedReason = "consecutive_empty_200";
            console.warn(`[backfill] 3 consecutive empty HTTP 200 responses; stopping cleanly to avoid wasting runner time.`);
            break;
          }
          continue;
        }
        if (res.status !== 200) {
          daysFailedThisRun += 1;
          console.warn(`[backfill] HTTP ${res.status} on ${day.date} (${url}); skipping.`);
          continue;
        }
        consecutiveEmpty200 = 0;
        const parsed = await extractAllUnitsTable(page, day.date);
        if (!parsed.ok) {
          daysFailedThisRun += 1;
          console.warn(`[backfill] All-units table missing/incomplete on ${day.date} (headers=${JSON.stringify(parsed.headers)}); skipping.`);
          continue;
        }
        const focusRows = parsed.rows
          .map((r) => ({ ...r, machine: normalizeMachineName(r.machine) }))
          .filter((r) => isFocusMachine(r.machine));
        const mCnt = new Set(focusRows.map((r) => r.machine)).size;
        console.log(`[backfill] [${i + 1}/${targetDays.length}] ${day.date}: ${focusRows.length} focus units across ${mCnt} machines (total table rows=${parsed.rows.length})`);
        if (focusRows.length > 0) {
          collected.push(...focusRows);
          daysCompletedThisRun += 1;
        } else {
          daysFailedThisRun += 1;
        }

        if (daysCompletedThisRun > 0 && daysCompletedThisRun % checkpointEvery === 0) {
          flushCheckpoint(collected);
        }
      }
    } else {
      // PER-MACHINE ?kishu= MODE (includes full BB/RB/合算 columns)
      console.log(`[backfill] Running in PER-MACHINE mode (${targetDays.length} day(s) queued this run)...`);
      for (let i = 0; i < targetDays.length; i++) {
        if (Date.now() >= deadlineMs) {
          stoppedReason = "time_budget";
          console.log(`[backfill] Reached ${timeBudgetMin}m time budget cleanly after ${daysCompletedThisRun} day(s).`);
          break;
        }
        const day = targetDays[i];
        await politeDelay(delayMs);
        console.log(`[backfill] [${i + 1}/${targetDays.length}] Visiting report page ${day.date}: ${day.report_url}`);
        const repRes = await safeGoto(page, day.report_url, MINREPO_TAG_URL);
        if (repRes.blocked) {
          stoppedReason = `blocked_http_${repRes.status}`;
          console.warn(`[backfill] BLOCKED/CAPTCHA on report ${day.date}; stopping cleanly.`);
          break;
        }
        if (repRes.empty200) {
          consecutiveEmpty200 += 1;
          daysFailedThisRun += 1;
          console.warn(`[backfill] Report ${day.date} returned empty HTTP 200 (consecutiveEmpty200=${consecutiveEmpty200}).`);
          if (consecutiveEmpty200 >= 3) {
            stoppedReason = "consecutive_empty_200";
            console.warn(`[backfill] 3 consecutive empty HTTP 200 responses; stopping cleanly (likely runner IP or temporary throttle).`);
            break;
          }
          continue;
        }
        if (repRes.status !== 200) {
          daysFailedThisRun += 1;
          console.warn(`[backfill] Report ${day.date} returned HTTP ${repRes.status}; skipping.`);
          continue;
        }
        consecutiveEmpty200 = 0;

        const rawLinks = await page.evaluate(() => {
          return Array.from(document.querySelectorAll('a[href*="kishu="]')).map((a) => ({
            text: (a.innerText || "").trim(),
            href: a.href,
          }));
        });

        const discovered = [];
        const seenNorm = new Set();
        for (const lk of rawLinks) {
          let decodedQ = "";
          try {
            decodedQ = new URL(lk.href).searchParams.get("kishu") || "";
          } catch {
            decodedQ = lk.text;
          }
          const normName = normalizeMachineName(decodedQ || lk.text);
          if (!isFocusMachine(normName) || seenNorm.has(normName)) continue;
          seenNorm.add(normName);
          discovered.push({ normName, href: lk.href });
        }

        console.log(`[backfill] ${day.date}: discovered ${discovered.length} focus machines -> [${discovered.map((d) => d.normName).join(", ")}]`);
        if (discovered.length === 0) {
          daysFailedThisRun += 1;
          continue;
        }

        let dayRowCount = 0;
        let stoppedMidDay = false;
        for (const fm of discovered) {
          await politeDelay(delayMs);
          const mRes = await safeGoto(page, fm.href, day.report_url);
          if (mRes.blocked) {
            stoppedReason = `blocked_http_${mRes.status}`;
            stoppedMidDay = true;
            console.warn(`[backfill] BLOCKED/CAPTCHA on ${day.date} / ${fm.normName}; stopping cleanly.`);
            break;
          }
          if (mRes.empty200) {
            consecutiveEmpty200 += 1;
            console.warn(`[backfill] Empty HTTP 200 on ${day.date} / ${fm.normName} (consecutiveEmpty200=${consecutiveEmpty200}).`);
            if (consecutiveEmpty200 >= 3) {
              stoppedReason = "consecutive_empty_200";
              stoppedMidDay = true;
              console.warn(`[backfill] 3 consecutive empty HTTP 200 responses mid-day; stopping cleanly & committing prior days.`);
              break;
            }
            continue;
          }
          if (mRes.status !== 200) {
            console.warn(`[backfill] HTTP ${mRes.status} on ${day.date} / ${fm.normName}; skipping machine.`);
            continue;
          }
          consecutiveEmpty200 = 0;
          const rows = await extractUnitRowsForMachine(page, day.date, fm.normName);
          if (rows.length > 0) {
            collected.push(...rows);
            dayRowCount += rows.length;
          }
        }
        if (dayRowCount > 0 && !stoppedMidDay) {
          daysCompletedThisRun += 1;
          console.log(`[backfill] ${day.date}: collected ${dayRowCount} unit rows.`);
        } else if (stoppedMidDay) {
          // Do not commit a partial day's rows if aborted mid-day, so next run retries the whole day cleanly
          const beforeLen = collected.length;
          for (let k = collected.length - 1; k >= 0; k--) {
            if (collected[k].date === day.date) collected.splice(k, 1);
          }
          console.log(`[backfill] Rolled back ${beforeLen - collected.length} partial rows for ${day.date} so next run completes it cleanly.`);
        }
        if (stoppedMidDay) break;

        if (daysCompletedThisRun > 0 && daysCompletedThisRun % checkpointEvery === 0) {
          flushCheckpoint(collected);
        }
      }
    }

    flushCheckpoint(collected);
    await context.close();
  } finally {
    await browser.close();
  }

  const remainingAfter = queryJson(`
    SELECT COUNT(*) AS cnt
    FROM daily_results d
    WHERE d.date >= '${dateFrom}' AND d.date <= '${dateTo}'
      AND d.report_url IS NOT NULL AND d.report_url != ''
      AND NOT EXISTS (
        SELECT 1 FROM unit_daily_results u WHERE u.date = d.date
      );
  `);
  const remCnt = remainingAfter.length ? Number(remainingAfter[0].cnt) : -1;
  console.log(
    `[backfill] DONE: mode=${allUnitsSuffix ? "single_page" : "per_machine"}, reason=${stoppedReason}, completed_days=${daysCompletedThisRun}, failed_days=${daysFailedThisRun}, remaining_missing_days=${remCnt}`
  );
}

main().catch((err) => {
  console.error("[backfill] Fatal error:", err);
  process.exit(1);
});
