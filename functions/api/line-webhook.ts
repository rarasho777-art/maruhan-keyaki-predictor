import { askAiAdvisor } from "../../lib/ai-advisor";

interface LineWebhookEnv {
  LINE_CHANNEL_SECRET?: string;
  LINE_CHANNEL_ACCESS_TOKEN?: string;
  GEMINI_API_KEY?: string;
  GEMINI_MODEL?: string;
  GITHUB_TOKEN?: string;
  GITHUB_REPO?: string;
  GITHUB_BRANCH?: string;
  ASSETS?: {
    fetch: (input: RequestInfo | URL, init?: RequestInit) => Promise<Response>;
  };
}

interface PagesContext {
  request: Request;
  env: LineWebhookEnv;
  waitUntil?: (promise: Promise<unknown>) => void;
}

type CapturedSource = "line" | "x";
type ClosedDaySource = "manual" | "line" | "x";

interface ClosedDayEntry {
  date: string;
  reason: string;
  source: ClosedDaySource;
}

interface ClosedDayDispatchPayload {
  action: "add" | "remove";
  items: ClosedDayEntry[];
}

interface CapturedItem {
  source: CapturedSource;
  text: string;
  closedDays: ClosedDayEntry[];
  ocrModel?: string;
  ocrError?: {
    step: string;
    status: number;
    reason: string;
    detail?: string;
    triedModels?: string[];
  };
}

interface ManualClosedCommand {
  action: "add" | "remove";
  items: ClosedDayEntry[];
  invalid: boolean;
}

const DOW_JP = ["日", "月", "火", "水", "木", "金", "土"];
const FETCH_TIMEOUT_MS = 4500;
const GEMINI_TIMEOUT_MS = 22000; // 22s per Gemini OCR attempt (runs inside waitUntil + Push 2-stage flow)
const GEMINI_TOTAL_BUDGET_MS = 25000; // Cap total OCR time (primary + fallback) within 25s
const MAX_IMAGE_BYTES = 8 * 1024 * 1024; // 8MB safety cap for Cloudflare Workers

// Pure standard Promise.race timeout wrapper (avoids AbortSignal.timeout compatibility issues in Workers)
async function fetchWithTimeout(
  url: string,
  init: RequestInit,
  timeoutMs = FETCH_TIMEOUT_MS,
  label = "fetch"
): Promise<Response> {
  let timerId: ReturnType<typeof setTimeout> | undefined;
  const timeoutPromise = new Promise<never>((_, reject) => {
    timerId = setTimeout(() => {
      const err = new Error(`${label} timed out after ${timeoutMs}ms`);
      err.name = "TimeoutError";
      reject(err);
    }, timeoutMs);
  });
  try {
    return await Promise.race([fetch(url, init), timeoutPromise]);
  } finally {
    if (timerId !== undefined) clearTimeout(timerId);
  }
}

// Standard, stack-safe Base64 encoder using 3KB (multiple-of-3) chunks + standard btoa()
// Avoids both String.fromCharCode(...chunk) spread overflow and non-standard Uint8Array.toBase64
function arrayBufferToBase64(buf: ArrayBuffer): string {
  const bytes = new Uint8Array(buf);
  const len = bytes.length;
  if (len === 0) return "";
  const chunks: string[] = [];
  const chunkSize = 3072; // 3KB (exact multiple of 3 bytes so each chunk encodes cleanly without mid-stream '=')
  for (let i = 0; i < len; i += chunkSize) {
    const end = Math.min(i + chunkSize, len);
    let binary = "";
    for (let j = i; j < end; j++) {
      binary += String.fromCharCode(bytes[j]);
    }
    chunks.push(btoa(binary));
  }
  return chunks.join("");
}

function timingSafeEqualStr(a: string, b: string): boolean {
  const enc = new TextEncoder();
  const ab = enc.encode(a);
  const bb = enc.encode(b);
  if (ab.length !== bb.length) return false;
  let diff = 0;
  for (let i = 0; i < ab.length; i++) {
    diff |= ab[i] ^ bb[i];
  }
  return diff === 0;
}

async function verifyLineSignature(
  rawBody: string,
  signature: string | null,
  channelSecret: string
): Promise<boolean> {
  if (!signature || !channelSecret) return false;
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    enc.encode(channelSecret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const sigBuf = await crypto.subtle.sign("HMAC", key, enc.encode(rawBody));
  const expected = arrayBufferToBase64(sigBuf);
  return timingSafeEqualStr(signature, expected);
}

async function replyLine(replyToken: string, text: string, accessToken: string): Promise<boolean> {
  if (!replyToken || !accessToken) return false;
  try {
    const resp = await fetchWithTimeout(
      "https://api.line.me/v2/bot/message/reply",
      {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accessToken}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          replyToken,
          messages: [{ type: "text", text: text.slice(0, 1800) }],
        }),
      },
      FETCH_TIMEOUT_MS,
      "LINE reply"
    );
    if (!resp.ok) {
      const errBody = await resp.text().catch(() => "");
      console.error(`[line-webhook] LINE reply failed HTTP ${resp.status}: ${errBody.slice(0, 200)}`);
      return false;
    }
    return true;
  } catch (err) {
    console.error(`[line-webhook] LINE reply exception: ${err instanceof Error ? err.message : String(err)}`);
    return false;
  }
}

async function pushLine(userId: string, text: string, accessToken: string): Promise<boolean> {
  if (!userId || !accessToken) return false;
  try {
    const resp = await fetchWithTimeout(
      "https://api.line.me/v2/bot/message/push",
      {
        method: "POST",
        headers: {
          Authorization: `Bearer ${accessToken}`,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          to: userId,
          messages: [{ type: "text", text: text.slice(0, 1800) }],
        }),
      },
      FETCH_TIMEOUT_MS,
      "LINE push"
    );
    if (!resp.ok) {
      const errBody = await resp.text().catch(() => "");
      console.error(`[line-webhook] LINE push failed HTTP ${resp.status}: ${errBody.slice(0, 200)}`);
      return false;
    }
    return true;
  } catch (err) {
    console.error(`[line-webhook] LINE push exception: ${err instanceof Error ? err.message : String(err)}`);
    return false;
  }
}

async function sendLineMessage(
  replyToken: string,
  userId: string,
  text: string,
  accessToken: string
): Promise<{ sent: boolean; via: "reply" | "push" | "none" }> {
  if (!accessToken) return { sent: false, via: "none" };
  if (replyToken) {
    const replied = await replyLine(replyToken, text, accessToken);
    if (replied) return { sent: true, via: "reply" };
  }
  if (userId) {
    const pushed = await pushLine(userId, text, accessToken);
    if (pushed) return { sent: true, via: "push" };
  }
  return { sent: false, via: "none" };
}

function getJstTodayStr(now = new Date()): string {
  const jstMs = now.getTime() + 9 * 60 * 60 * 1000;
  const d = new Date(jstMs);
  const y = d.getUTCFullYear();
  const m = String(d.getUTCMonth() + 1).padStart(2, "0");
  const day = String(d.getUTCDate()).padStart(2, "0");
  return `${y}-${m}-${day}`;
}

function addDays(dateStr: string, delta: number): string {
  const [y, m, d] = dateStr.split("-").map(Number);
  const dt = new Date(Date.UTC(y, m - 1, d + delta));
  const yy = dt.getUTCFullYear();
  const mm = String(dt.getUTCMonth() + 1).padStart(2, "0");
  const dd = String(dt.getUTCDate()).padStart(2, "0");
  return `${yy}-${mm}-${dd}`;
}

function formatDateWithDow(dateStr: string): string {
  const [y, m, d] = dateStr.split("-").map(Number);
  const dt = new Date(Date.UTC(y, m - 1, d));
  const dow = DOW_JP[dt.getUTCDay()] || "";
  return `${dateStr}(${dow})`;
}

function normalizeTextForDates(text: string): string {
  return text
    .replace(/[０-９]/g, (c) => String.fromCharCode(c.charCodeAt(0) - 0xfee0))
    .replace(/[／]/g, "/")
    .replace(/[－ー―‐]/g, "-")
    .replace(/[：]/g, ":")
    .replace(/[，、]/g, ",")
    .replace(/\u3000/g, " ");
}

function resolveValidDate(
  year: number | null,
  month: number,
  day: number,
  refDateStr: string
): string | null {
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
  if (
    check.getUTCFullYear() !== targetYear ||
    check.getUTCMonth() !== month - 1 ||
    check.getUTCDate() !== day
  ) {
    return null;
  }
  return `${targetYear}-${String(month).padStart(2, "0")}-${String(day).padStart(2, "0")}`;
}

interface MatchedDateToken {
  date: string;
  start: number;
  end: number;
}

function extractDateTokens(normalizedText: string, refDateStr: string): MatchedDateToken[] {
  const results: MatchedDateToken[] = [];
  const usedRanges: Array<[number, number]> = [];
  const overlaps = (s: number, e: number) => usedRanges.some(([a, b]) => s < b && e > a);

  // 1. YYYY-MM-DD / YYYY/MM/DD / YYYY.MM.DD / YYYY年M月D日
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

  // 2. M/D or M月D日 (without year; avoid matching times like 9:00 or probabilities like 1/150)
  const shortRe = /(?:^|[^\d\/\-:])(\d{1,2})\s*(?:\/|月)\s*(\d{1,2})(?:日)?(?=$|[^\d\/])/g;
  for (const m of normalizedText.matchAll(shortRe)) {
    const fullStr = m[0];
    const leadOffset = /^\d/.test(fullStr) ? 0 : 1;
    const start = (m.index ?? 0) + leadOffset;
    const end = (m.index ?? 0) + fullStr.length;
    if (overlaps(start, end)) continue;
    const month = Number(m[1]);
    const day = Number(m[2]);
    // Guard against pachislot probability like "1/120" (day > 31 already rejected) or "1/15" inside "確率1/15"
    const before = normalizedText.slice(Math.max(0, start - 4), start);
    if (/(?:確率|合算|ベル|小役)$/.test(before)) continue;
    const date = resolveValidDate(null, month, day, refDateStr);
    if (date) {
      usedRanges.push([start, end]);
      results.push({ date, start, end });
    }
  }

  return results.sort((a, b) => a.start - b.start);
}

function dedupeClosedEntries(entries: ClosedDayEntry[]): ClosedDayEntry[] {
  const byDate = new Map<string, ClosedDayEntry>();
  for (const e of entries) {
    const prev = byDate.get(e.date);
    if (!prev || (prev.source !== "manual" && e.source === "manual")) {
      byDate.set(e.date, e);
    }
  }
  return Array.from(byDate.values()).sort((a, b) => a.date.localeCompare(b.date));
}

function parseManualClosedDayCommand(rawText: string, refDateStr: string): ManualClosedCommand | null {
  const trimmed = rawText.trim();
  const normalized = normalizeTextForDates(trimmed);

  // Explicit delete command: "店休日削除: 2026-12-15" / "店休日解除: 12/15"
  const delMatch = normalized.match(/^(?:店休日削除|店休日解除|店休削除|店休解除)\s*(?::|\s+)\s*([\s\S]+)$/);
  if (delMatch) {
    const tokens = extractDateTokens(delMatch[1], refDateStr);
    if (tokens.length === 0) return { action: "remove", items: [], invalid: true };
    const items: ClosedDayEntry[] = tokens.map((t) => ({
      date: t.date,
      reason: "手動解除",
      source: "manual",
    }));
    return { action: "remove", items: dedupeClosedEntries(items), invalid: false };
  }

  // Explicit colon command: "店休日: 2026-12-15" / "店休日: 12/15" / "店休: 12/15, 12/22"
  const colonMatch = normalized.match(/^(?:店休日|店休|休業日)\s*:\s*([\s\S]+)$/);
  // Single-line space command directly followed by a date: "店休日 2026-12-15" or "店休日 12/15"
  const spaceMatch = !colonMatch && !normalized.includes("\n")
    ? normalized.match(/^(?:店休日|店休|休業日)\s+(\d{4}[-\/.年]\d{1,2}[-\/.月]\d{1,2}日?|\d{1,2}[\/月]\d{1,2}日?)(.*)$/)
    : null;

  if (!colonMatch && !spaceMatch) return null;

  const rest = colonMatch ? colonMatch[1] : `${spaceMatch![1]}${spaceMatch![2] || ""}`;
  const tokens = extractDateTokens(rest, refDateStr);
  if (tokens.length === 0) {
    return { action: "add", items: [], invalid: true };
  }

  // Extract optional custom reason after removing matched dates & punctuation
  let reasonText = rest;
  for (const t of [...tokens].reverse()) {
    reasonText = reasonText.slice(0, t.start) + " " + reasonText.slice(t.end);
  }
  reasonText = reasonText
    .replace(/\([月火水木金土日]\)/g, " ")
    .replace(/[,、・\/]/g, " ")
    .replace(/\s+/g, " ")
    .trim();
  const reason = reasonText ? `手動登録（${reasonText.slice(0, 60)}）` : "手動登録";

  const items: ClosedDayEntry[] = tokens.map((t) => ({
    date: t.date,
    reason,
    source: "manual",
  }));
  return { action: "add", items: dedupeClosedEntries(items), invalid: false };
}

const CLOSED_STRONG_RE =
  /(?:店休日|店休(?!明け|なし|無し)|休業日|臨時休業|(?:新台入替|入替|設備点検|大型設備変更|メンテナンス|変更)準備(?:のため|の為|につき)?[^\n。]{0,10}(?:お休み|休業|休み)|(?:当店|店舗|マルハン水戸けやき台|マルハンけやき台)(?:は|も)?[^\n。]{0,8}(?:お休み|休業)|お休み(?:となります|とさせていただきます|させていただきます|いたします|します|といたします))/;
const CLOSED_EXCLUDE_RE =
  /(?:店休明け|店休なし|店休無し|お休みの方|フードコーナー|食堂が?お休み)/;
const OPEN_EVENT_RE = /(?:新装開店|新台入替|開店予定|リフレッシュオープン|リニューアルオープン|グランドオープン)/;

function detectClosedDaysFromText(
  rawText: string,
  refDateStr: string,
  source: CapturedSource
): ClosedDayEntry[] {
  let effectiveRef = refDateStr;
  const postedMatch = rawText.match(/^POSTED_AT\s*[:：]\s*(\d{4}-\d{2}-\d{2})/m);
  if (postedMatch) {
    effectiveRef = postedMatch[1];
  }

  const found: ClosedDayEntry[] = [];
  const lines = rawText.split(/\r?\n/);

  // 1. Explicit CLOSED_DATE metadata emitted by Gemini OCR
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

  // 2. Clause-by-clause text detection
  for (let li = 0; li < lines.length; li++) {
    const rawLine = lines[li].trim();
    if (!rawLine || /^(?:SOURCE|POSTED_AT|CLOSED_DATE)\s*[:：]/i.test(rawLine)) continue;
    const normLine = normalizeTextForDates(rawLine);

    const clauses = normLine.split(/[。！？!?‼⁉]+/).map((c) => c.trim()).filter(Boolean);
    for (const clause of clauses) {
      if (CLOSED_EXCLUDE_RE.test(clause)) continue;
      if (!CLOSED_STRONG_RE.test(clause)) continue;

      const reasonSnippet = clause.slice(0, 48);
      const reason = `自動検知（${source === "x" ? "参考X" : "公式LINE"}: ${reasonSnippet}）`;

      const tokens = extractDateTokens(clause, effectiveRef);
      const validTokens = tokens.filter((t) => {
        const after = clause.slice(t.end, t.end + 14);
        const before = clause.slice(Math.max(0, t.start - 10), t.start);
        // Skip opening date like "12/17(木)新台入替" when co-occurring with "12/16(水)店休日"
        if (OPEN_EVENT_RE.test(after) && !/(?:店休|休業|休み)/.test(before)) {
          return false;
        }
        return true;
      });

      if (validTokens.length > 0) {
        for (const t of validTokens) {
          found.push({ date: t.date, reason, source });
        }
        continue;
      }

      // Check relative date words in the same clause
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

      // Fallback: check immediately preceding non-empty line if it carries a standalone date
      for (let pi = li - 1; pi >= Math.max(0, li - 2); pi--) {
        const prevLine = normalizeTextForDates(lines[pi].trim());
        if (!prevLine || /^(?:SOURCE|POSTED_AT|CLOSED_DATE)\s*:/i.test(prevLine)) continue;
        if (OPEN_EVENT_RE.test(prevLine)) break;
        const prevTokens = extractDateTokens(prevLine, effectiveRef);
        if (prevTokens.length > 0) {
          for (const t of prevTokens) {
            found.push({ date: t.date, reason, source });
          }
        }
        break;
      }
    }
  }

  return dedupeClosedEntries(found);
}

function isBareXUrlOnly(text: string): boolean {
  const trimmed = text.trim();
  return /^https?:\/\/(?:x|twitter)\.com\/\S+$/i.test(trimmed);
}

function parseQuestionCommand(rawText: string): string | null {
  const trimmed = rawText.trim();
  const m = trimmed.match(/^(?:[？?]\s*|相談\s*[:：]\s*|質問\s*[:：]\s*)([\s\S]+)$/);
  if (!m) return null;
  const q = m[1].trim();
  return q.length > 0 ? q : null;
}

function parseMemoCommand(rawText: string): string | null {
  const trimmed = rawText.trim();
  const m = trimmed.match(/^(?:メモ|考察)\s*[:：]\s*([\s\S]+)$/);
  if (!m) return null;
  const memo = m[1].trim();
  return memo.length > 0 ? memo : null;
}

function classifyTextMessage(rawText: string, refDateStr: string): CapturedItem {
  const trimmed = rawText.trim();

  // Explicit override prefixes: "X: ..." or "LINE: ..."
  const explicitX = trimmed.match(/^(?:\[X\]|X\s*[:：]|Ｘ\s*[:：])\s*([\s\S]*)$/i);
  if (explicitX) {
    const text = explicitX[1].trim() || trimmed;
    return { source: "x", text, closedDays: detectClosedDaysFromText(text, refDateStr, "x") };
  }
  const explicitLine = trimmed.match(/^(?:\[LINE\]|LINE\s*[:：]|ライン\s*[:：])\s*([\s\S]*)$/i);
  if (explicitLine) {
    const text = explicitLine[1].trim() || trimmed;
    return { source: "line", text, closedDays: detectClosedDaysFromText(text, refDateStr, "line") };
  }

  // Automatic X (@bugten_maruhan / @nasp_kyk) heuristics
  const looksLikeX =
    /(?:x\.com|twitter\.com)\/(?:bugten_maruhan|nasp_kyk)/i.test(trimmed) ||
    /@(?:bugten_maruhan|nasp_kyk)/i.test(trimmed) ||
    /(?:ナスノ|ナスP|白軍手|全身全霊|ﾄﾞｽｺｲ|ドスコイ|充電完了|仕掛け考察|結果振り返り|ポスト解析|毎日推し|毎日探せ)/.test(
      trimmed
    );

  const source: CapturedSource = looksLikeX ? "x" : "line";
  return { source, text: trimmed, closedDays: detectClosedDaysFromText(trimmed, refDateStr, source) };
}

// Fast OCR model priority: gemini-3.5-flash-lite first (proven fast & active), fallback to gemini-2.5-flash
const DEFAULT_GEMINI_OCR_MODELS = ["gemini-3.5-flash-lite", "gemini-2.5-flash"];

function buildGeminiGenerationConfig(cleanModel: string, includeThinking = true): Record<string, unknown> {
  const cfg: Record<string, unknown> = {
    temperature: 0.1,
    maxOutputTokens: 1024,
  };
  if (includeThinking) {
    if (/^gemini-3\./i.test(cleanModel)) {
      // Gemini 3.x uses thinkingLevel ("minimal" for fastest OCR)
      cfg.thinkingConfig = { thinkingLevel: "minimal" };
    } else if (/^gemini-2\.5-/i.test(cleanModel)) {
      // Gemini 2.5 uses thinkingBudget (0 disables thinking for fastest OCR)
      cfg.thinkingConfig = { thinkingBudget: 0 };
    }
  }
  return cfg;
}

interface GeminiAttemptResult {
  ok: boolean;
  status: number;
  model: string;
  text?: string;
  apiMessage?: string;
  retryable: boolean;
}

function formatCaughtError(err: unknown): string {
  if (err instanceof Error) {
    const isTimeout = err.name === "TimeoutError" || err.name === "AbortError";
    return isTimeout ? `タイムアウト: ${err.message}` : `${err.name}: ${err.message}`;
  }
  return String(err);
}

function classifyGeminiError(status: number, apiMessage: string): string {
  const lower = apiMessage.toLowerCase();
  if (status === 408 || lower.includes("timeout") || lower.includes("timed out")) {
    return `Gemini API 応答タイムアウト（${GEMINI_TIMEOUT_MS}ms超過）`;
  }
  if (status === 400) {
    if (lower.includes("api key not valid") || lower.includes("api_key_invalid")) {
      return "GEMINI_API_KEY が無効です（APIキーを再確認してください）";
    }
    return "Gemini API リクエスト不正（画像形式またはパラメータエラー）";
  }
  if (status === 401) return "GEMINI_API_KEY 認証エラー（キーが無効または期限切れ）";
  if (status === 403) return "GEMINI_API_KEY 権限エラー（API未有効化・地域制限・課金制限など）";
  if (status === 404) return "指定したGeminiモデルが利用不可（Cloudflare Pagesの環境変数 GEMINI_MODEL で有効なモデルを指定してください）";
  if (status === 429) return "Gemini API レート制限または無料枠上限に達しました";
  if (status === 500 || status === 502 || status === 503 || status === 504) {
    return "Gemini API 側の一時障害または混雑です";
  }
  return `Gemini API エラー (HTTP ${status})`;
}

async function callGeminiGenerateContent(
  model: string,
  geminiApiKey: string,
  prompt: string,
  mimeType: string,
  b64: string,
  timeoutMs = GEMINI_TIMEOUT_MS,
  includeThinking = true
): Promise<GeminiAttemptResult> {
  const cleanModel = model.replace(/^models\//, "").trim();
  const endpoint = `https://generativelanguage.googleapis.com/v1beta/models/${encodeURIComponent(cleanModel)}:generateContent`;

  let resp: Response;
  try {
    resp = await fetchWithTimeout(
      endpoint,
      {
        method: "POST",
        headers: {
          "Content-Type": "application/json",
          "x-goog-api-key": geminiApiKey,
        },
        body: JSON.stringify({
          contents: [
            {
              parts: [
                { text: prompt },
                { inline_data: { mime_type: mimeType, data: b64 } },
              ],
            },
          ],
          generationConfig: buildGeminiGenerationConfig(cleanModel, includeThinking),
        }),
      },
      timeoutMs,
      `Gemini(${cleanModel})`
    );
  } catch (err) {
    const isTimeout = err instanceof Error && (err.name === "TimeoutError" || err.name === "AbortError");
    const msg = formatCaughtError(err);
    console.error(`[line-webhook] Gemini fetch error model=${cleanModel}: ${msg}`);
    return {
      ok: false,
      status: isTimeout ? 408 : 503,
      model: cleanModel,
      apiMessage: msg.slice(0, 220),
      retryable: true,
    };
  }

  if (!resp.ok) {
    const rawErr = await resp.text().catch(() => "");
    let apiMessage = "";
    try {
      const parsed = JSON.parse(rawErr) as { error?: { message?: string; status?: string } };
      apiMessage = parsed?.error?.message || parsed?.error?.status || "";
    } catch {
      apiMessage = rawErr.replace(/\s+/g, " ").trim();
    }
    const cleanMsg = apiMessage.slice(0, 220);
    console.error(`[line-webhook] Gemini HTTP ${resp.status} model=${cleanModel}: ${cleanMsg}`);

    const lower = cleanMsg.toLowerCase();
    // Safety net: if a model rejects thinkingConfig with 400, retry once without thinkingConfig
    if (
      includeThinking &&
      resp.status === 400 &&
      (lower.includes("thinking") || lower.includes("thinkingconfig") || lower.includes("thinkinglevel") || lower.includes("thinkingbudget"))
    ) {
      return callGeminiGenerateContent(cleanModel, geminiApiKey, prompt, mimeType, b64, Math.min(timeoutMs, 15000), false);
    }

    const isInvalidKey = lower.includes("api key not valid") || lower.includes("api_key_invalid");
    const retryable = !isInvalidKey && [404, 429, 500, 502, 503, 504].includes(resp.status);
    return { ok: false, status: resp.status, model: cleanModel, apiMessage: cleanMsg, retryable };
  }

  const gemData = (await resp.json().catch(() => ({}))) as {
    candidates?: Array<{ content?: { parts?: Array<{ text?: string }> } }>;
  };
  const rawExtracted =
    gemData?.candidates?.[0]?.content?.parts
      ?.map((p) => p.text || "")
      .join("\n")
      .trim() || "";

  return { ok: true, status: 200, model: cleanModel, text: rawExtracted, retryable: false };
}

async function ocrImageWithGemini(
  messageId: string,
  lineAccessToken: string,
  geminiApiKey: string,
  refDateStr: string,
  preferredModel?: string
): Promise<CapturedItem> {
  let step = "1.画像取得";
  try {
    const imgResp = await fetchWithTimeout(
      `https://api-data.line.me/v2/bot/message/${messageId}/content`,
      {
        headers: { Authorization: `Bearer ${lineAccessToken}` },
      },
      FETCH_TIMEOUT_MS,
      "LINE image download"
    );
    if (!imgResp.ok) {
      console.error(`[line-webhook] LINE image download failed HTTP ${imgResp.status} messageId=${messageId}`);
      return {
        source: "line",
        text: `[画像取得失敗 HTTP ${imgResp.status}]`,
        closedDays: [],
        ocrError: {
          step,
          status: imgResp.status,
          reason: "LINEサーバーからの画像データ取得に失敗しました（LINE_CHANNEL_ACCESS_TOKEN を確認してください）",
        },
      };
    }

    const rawContentType = imgResp.headers.get("content-type") || "image/jpeg";
    const mimeType = rawContentType.split(";")[0].trim() || "image/jpeg";
    const imgBuf = await imgResp.arrayBuffer();
    if (imgBuf.byteLength > MAX_IMAGE_BYTES) {
      const mb = (imgBuf.byteLength / (1024 * 1024)).toFixed(1);
      return {
        source: "line",
        text: `[画像サイズ超過 ${mb}MB]`,
        closedDays: [],
        ocrError: {
          step,
          status: 413,
          reason: `画像サイズが大きすぎます（${mb}MB／上限8MB）。スクリーンショット等を送信してください`,
        },
      };
    }

    step = "2.Base64変換";
    const b64 = arrayBufferToBase64(imgBuf);

    step = "3.Gemini送信";
    if (!geminiApiKey.trim()) {
      return {
        source: "line",
        text: "[画像配信を受信（GEMINI_API_KEY未設定のため画像内文字は未解析）]",
        closedDays: [],
        ocrError: {
          step,
          status: 503,
          reason: "Cloudflare Pages の環境変数 GEMINI_API_KEY が未設定です",
          detail: "Settings > Environment variables（Production）に GEMINI_API_KEY を設定して再デプロイしてください。",
        },
      };
    }

    const prompt = [
      "これはパチスロ店（マルハン水戸けやき台店）の『公式LINE告知画像』または『参考X（@bugten_maruhan ナスノ店長 / @nasp_kyk ナスP）の投稿スクリーンショット』です。",
      "以下のルールで正確に読み取って出力してください：",
      "・1行目に必ず媒体判定を書く：X（Twitter）の投稿画面や @bugten_maruhan / @nasp_kyk の表示・リプライ/リポスト/いいねアイコンがある場合は `SOURCE: X`、それ以外（LINE告知画像・LINEトーク画面等）は `SOURCE: LINE`。",
      "・Xの投稿日時が読み取れる場合のみ、2行目に `POSTED_AT: YYYY-MM-DD HH:MM`（24時間表記）を書く（不明なら省略）。",
      "・画像内に店休日・休業日・新台入替準備のためのお休みの記載が明確にある場合のみ、次の行に `CLOSED_DATE: YYYY-MM-DD`（複数日ある場合はカンマ区切り、年が不明なら `MM/DD`）を書く（該当なければ省略）。",
      "・その次の行から本文と画像内の情報を漏れなく簡潔に出力：",
      "  1. 投稿者名・本文（特に「ナスノ」「ナスP」「全身全霊」「白軍手」「ﾄﾞｽｺｲ」「充電完了」「仕掛け考察」「結果振り返り」等の示唆ワード・絵文字を省略せずそのまま記載）",
      "  2. 対象日・曜日・抽選時間・開店時間",
      "  3. 記載されている機種名（キングハナハナ / ニューキングハナハナV / ドラゴンハナハナ閃光 / スターハナハナ / マイジャグラー / ハッピージャグラー / ファンキージャグラー / ゴーゴージャグラー / ジャグラーガールズ / ハナハナ / ジャグラー / ノーマルAタイプ / 円島など）",
      "  4. イベント・仕掛け文言（周年月間 / 7の日 / 5の日 / 4の日 / 全身全霊 / 新台入替 / 大型設備変更 / 増台 / 並び / 全台系 / 末尾など）",
      "  5. 店休日・休業日・新台入替準備によるお休み案内がある場合は、対象日と文言を省略せず正確に記載",
      "余計な前置きや解説は書かず、指定フォーマットと事実のみ出力してください。",
    ].join("\n");

    const modelQueue: string[] = [];
    const pref = (preferredModel || "").replace(/^models\//, "").trim();
    if (pref) {
      modelQueue.push(pref);
      const fallback = DEFAULT_GEMINI_OCR_MODELS.find((m) => m !== pref);
      if (fallback) modelQueue.push(fallback);
    } else {
      modelQueue.push(...DEFAULT_GEMINI_OCR_MODELS.slice(0, 2));
    }

    const triedModels: string[] = [];
    let winner: GeminiAttemptResult | null = null;
    let lastFailure: GeminiAttemptResult | null = null;
    const ocrStartedAt = Date.now();

    for (const model of modelQueue) {
      const remainingMs = GEMINI_TOTAL_BUDGET_MS - (Date.now() - ocrStartedAt);
      if (triedModels.length > 0 && remainingMs < 2500) {
        break;
      }
      const attemptTimeoutMs = Math.max(2500, Math.min(GEMINI_TIMEOUT_MS, remainingMs));
      triedModels.push(model);
      const res = await callGeminiGenerateContent(model, geminiApiKey.trim(), prompt, mimeType, b64, attemptTimeoutMs);
      if (res.ok) {
        winner = res;
        break;
      }
      lastFailure = res;
      if (!res.retryable) break;
    }

    if (!winner) {
      const st = lastFailure?.status || 500;
      const apiMsg = lastFailure?.apiMessage || "";
      const reason = classifyGeminiError(st, apiMsg);
      return {
        source: "line",
        text: `[画像配信を受信（AI読取エラー HTTP ${st}: ${reason}）]`,
        closedDays: [],
        ocrError: {
          step,
          status: st,
          reason,
          detail: apiMsg || undefined,
          triedModels,
        },
      };
    }

    const rawExtracted = winner.text || "";
    if (!rawExtracted) {
      return {
        source: "line",
        text: "[画像配信を受信（文字を検出できませんでした）]",
        closedDays: [],
        ocrModel: winner.model,
      };
    }

    let source: CapturedSource = "line";
    const lines = rawExtracted.split(/\r?\n/);
    const keptLines: string[] = [];
    for (const line of lines) {
      const srcMatch = line.trim().match(/^SOURCE\s*[:：]\s*(X|LINE)\s*$/i);
      if (srcMatch) {
        source = srcMatch[1].toUpperCase() === "X" ? "x" : "line";
        continue;
      }
      keptLines.push(line);
    }

    const rawWithoutSource = keptLines.join("\n").trim();
    if (
      source === "line" &&
      (/@(?:bugten_maruhan|nasp_kyk)/i.test(rawWithoutSource) ||
        /(?:ナスノ|ナスP|白軍手|全身全霊|ﾄﾞｽｺｲ|仕掛け考察|結果振り返り|ポスト解析)/.test(rawWithoutSource))
    ) {
      source = "x";
    }

    const closedDays = detectClosedDaysFromText(rawWithoutSource, refDateStr, source);
    const displayLines = keptLines.filter((l) => !/^CLOSED_DATE\s*[:：]/i.test(l.trim()));
    const cleaned = displayLines.join("\n").trim();

    return {
      source,
      text: cleaned ? `[画像AI読取]\n${cleaned}` : "[画像配信を受信（文字を検出できませんでした）]",
      closedDays,
      ocrModel: winner.model,
    };
  } catch (err) {
    const msg = formatCaughtError(err);
    console.error(`[line-webhook] ocrImageWithGemini exception at ${step}: ${msg}`);
    return {
      source: "line",
      text: `[画像処理エラー(${step}): ${msg}]`,
      closedDays: [],
      ocrError: {
        step,
        status: err instanceof Error && err.name === "TimeoutError" ? 408 : 500,
        reason: `${step}でエラーが発生しました`,
        detail: msg.slice(0, 220),
      },
    };
  }
}

interface DispatchResult {
  ok: boolean;
  status: number;
  reason?: string;
  detail?: string;
  missingEnv?: string[];
}

function formatDispatchErrorReply(prefix: string, dispatched: DispatchResult, preview?: string): string {
  const lines = [`⚠️ ${prefix} (HTTP ${dispatched.status})。`];
  if (dispatched.reason) lines.push(`【原因】${dispatched.reason}`);
  if (dispatched.detail) lines.push(`【詳細】${dispatched.detail}`);
  if (preview) lines.push(`\n【受信・読取内容】\n${preview}`);
  return lines.join("\n");
}

function encodeWorkflowInputB64(text: string, maxChars: number): string {
  const cleaned = text.replace(/\0/g, "").replace(/\r\n?/g, "\n").trim().slice(0, maxChars);
  if (!cleaned) return "";
  const bytes = new TextEncoder().encode(cleaned);
  const exactBuf = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
  return `b64:${arrayBufferToBase64(exactBuf)}`;
}

async function dispatchGithubUpdate(
  mode: "line_and_update" | "x_and_update" | "closed_day_only" | "save_note",
  lineText: string,
  xText: string,
  closedPayload: ClosedDayDispatchPayload | null,
  env: LineWebhookEnv,
  userNote = ""
): Promise<DispatchResult> {
  const ghToken = (env.GITHUB_TOKEN || "").trim();
  const ghRepo =
    (env.GITHUB_REPO || "")
      .trim()
      .replace(/^https?:\/\/github\.com\//i, "")
      .replace(/\.git$/i, "")
      .replace(/^\/+|\/+$/g, "") || "rarasho777-art/maruhan-keyaki-predictor";
  const ghBranch = (env.GITHUB_BRANCH || "main").trim() || "main";

  const missingEnv: string[] = [];
  if (!ghToken) missingEnv.push("GITHUB_TOKEN");
  if (missingEnv.length > 0) {
    return {
      ok: false,
      status: 503,
      missingEnv,
      reason: `Cloudflare Pagesの環境変数が未設定です（未設定: ${missingEnv.join(", ")}）`,
      detail: "Cloudflare Pages の Settings > Environment variables（Production）に設定後、再デプロイしてください。",
    };
  }

  // Encode all text/JSON inputs as single-line UTF-8 Base64 ("b64:...") so newlines, quotes,
  // brackets ([ ] 《 》), $, backticks, and full-width symbols never break GitHub Actions inputs or shell env
  const closedJson = closedPayload && closedPayload.items.length > 0 ? JSON.stringify(closedPayload) : "";
  const inputs = {
    mode,
    line_text: encodeWorkflowInputB64(lineText, 2400),
    x_text: encodeWorkflowInputB64(xText, 2400),
    closed_days: encodeWorkflowInputB64(closedJson, 1500),
    user_note: encodeWorkflowInputB64(userNote, 1800),
  };

  let resp: Response;
  try {
    resp = await fetchWithTimeout(
      `https://api.github.com/repos/${ghRepo}/actions/workflows/daily-predict.yml/dispatches`,
      {
        method: "POST",
        headers: {
          Authorization: `Bearer ${ghToken}`,
          Accept: "application/vnd.github+json",
          "X-GitHub-Api-Version": "2022-11-28",
          "Content-Type": "application/json",
          "User-Agent": "maruhan-keyaki-cf-pages-line-webhook",
        },
        body: JSON.stringify({
          ref: ghBranch,
          inputs,
        }),
      },
      FETCH_TIMEOUT_MS,
      "GitHub dispatch"
    );
  } catch (err) {
    const isTimeout = err instanceof Error && (err.name === "TimeoutError" || err.name === "AbortError");
    const msg = formatCaughtError(err);
    return {
      ok: false,
      status: isTimeout ? 408 : 503,
      reason: isTimeout
        ? `GitHub Actions API がタイムアウトしました（${FETCH_TIMEOUT_MS}ms超過）`
        : "GitHub Actions API への通信に失敗しました",
      detail: msg.slice(0, 180),
    };
  }

  if (resp.status === 204) {
    return { ok: true, status: 204 };
  }

  const rawErr = await resp.text().catch(() => "");
  let apiMessage = "";
  try {
    const parsedErr = JSON.parse(rawErr) as { message?: string };
    apiMessage = parsedErr?.message || "";
  } catch {
    apiMessage = rawErr.replace(/\s+/g, " ").trim();
  }

  let reason = `GitHub Actions API エラー (HTTP ${resp.status})`;
  if (resp.status === 401) {
    reason = "GITHUB_TOKEN が無効または期限切れです";
  } else if (resp.status === 403) {
    reason = "GITHUB_TOKEN に Actions 実行権限（actions:write / workflow）がありません";
  } else if (resp.status === 404) {
    reason = `リポジトリ（${ghRepo}）または daily-predict.yml / ブランチ（${ghBranch}）が見つかりません`;
  } else if (resp.status === 422) {
    reason = "ワークフロー入力エラー（daily-predict.yml の inputs 定義と不一致の可能性）";
  } else if (resp.status === 502 || resp.status === 503 || resp.status === 504) {
    reason = "GitHub Actions API が一時的に利用不可（障害または混雑）です。時間をおいて再送してください";
  }

  return {
    ok: false,
    status: resp.status,
    reason,
    detail: apiMessage ? apiMessage.slice(0, 180) : undefined,
  };
}

export async function onRequestGet(): Promise<Response> {
  return Response.json({ ok: true, service: "maruhan-keyaki-line-webhook" }, { status: 200 });
}

export async function onRequestPost(context: PagesContext): Promise<Response> {
  const { request, env } = context;
  const channelSecret = env.LINE_CHANNEL_SECRET || "";
  const accessToken = env.LINE_CHANNEL_ACCESS_TOKEN || "";
  const geminiApiKey = env.GEMINI_API_KEY || "";
  const geminiModel = env.GEMINI_MODEL || "";

  if (!channelSecret) {
    return Response.json({ ok: false, message: "LINE_CHANNEL_SECRET not configured" }, { status: 503 });
  }

  const rawBody = await request.text();
  const sig = request.headers.get("x-line-signature");
  const verified = await verifyLineSignature(rawBody, sig, channelSecret);
  if (!verified) {
    return Response.json({ ok: false, message: "Invalid signature" }, { status: 401 });
  }

  const payload = JSON.parse(rawBody || "{}") as {
    events?: Array<{
      type?: string;
      replyToken?: string;
      source?: { type?: string; userId?: string; groupId?: string; roomId?: string };
      message?: { type?: string; text?: string; id?: string };
    }>;
  };
  const events = Array.isArray(payload?.events) ? payload.events : [];
  if (events.length === 0) {
    // LINE Developers "Verify" webhook ping
    return Response.json({ ok: true, verified: true }, { status: 200 });
  }

  // Capture replyToken and push target (userId) upfront so even unexpected exceptions can still notify LINE
  let lastReplyToken = "";
  let lastTargetId = "";
  for (const ev of events) {
    if (ev?.replyToken) lastReplyToken = ev.replyToken;
    const target = ev?.source?.userId || ev?.source?.groupId || ev?.source?.roomId || "";
    if (target) lastTargetId = target;
  }

  const hasImageEvent = events.some(
    (ev) => ev?.type === "message" && ev?.message?.type === "image" && Boolean(ev?.message?.id)
  );

  // Question mode ("？...", "?...", "相談：...", "質問：...") — NO store ingestion / NO GitHub Actions
  // Uses 2-stage immediate Reply + Push API so complex AI analysis never times out
  if (!hasImageEvent) {
    const questionTexts: string[] = [];
    for (const ev of events) {
      if (ev?.type === "message" && ev?.message?.type === "text" && typeof ev.message.text === "string") {
        const q = parseQuestionCommand(ev.message.text);
        if (q) questionTexts.push(q);
      }
    }
    if (questionTexts.length > 0) {
      const combinedQuestion = questionTexts.join("\n");
      const ackSent = lastTargetId
        ? await replyLine(
            lastReplyToken,
            "🤖 最新データをもとにAI参謀が分析中です…\n（回答でき次第すぐにお送りします）",
            accessToken
          )
        : false;

      const processQuestionFlow = async (): Promise<void> => {
        try {
          const res = await askAiAdvisor(
            {
              question: combinedQuestion,
              channel: "line",
              requestUrl: request.url,
            },
            env
          );

          let msgText: string;
          if (res.ok && res.answer) {
            const metaParts: string[] = [];
            if (res.contextSummary?.target_date) metaParts.push(`対象:${res.contextSummary.target_date}`);
            if (res.contextSummary?.hall_latest_date) metaParts.push(`実績:${res.contextSummary.hall_latest_date}`);
            if (res.model) metaParts.push(res.model);
            const footer = metaParts.length > 0 ? `\n\n📊 参照: ${metaParts.join(" / ")}` : "";
            msgText = `🤖【AI作戦会議】\n${res.answer}${footer}`;
          } else {
            const errLines = [
              `⚠️ AI回答の生成に失敗しました (HTTP ${res.status})。`,
              `【原因】${res.reason || "不明なエラー"}`,
            ];
            if (res.triedModels && res.triedModels.length > 0) {
              errLines.push(`【試行モデル】${res.triedModels.join(" → ")}`);
            }
            if (res.detail) errLines.push(`【詳細】${res.detail}`);
            msgText = errLines.join("\n");
          }

          if (ackSent && lastTargetId) {
            await pushLine(lastTargetId, msgText, accessToken);
          } else {
            await sendLineMessage(lastReplyToken, lastTargetId, msgText, accessToken);
          }
        } catch (err) {
          const errText = formatCaughtError(err);
          console.error(`[line-webhook] Question flow exception: ${errText}`);
          const errMsg = `⚠️ AI相談処理中にエラーが発生しました。\n【詳細】${errText.slice(0, 260)}`;
          if (ackSent && lastTargetId) {
            await pushLine(lastTargetId, errMsg, accessToken);
          } else {
            await sendLineMessage(lastReplyToken, lastTargetId, errMsg, accessToken);
          }
        }
      };

      if (ackSent && typeof context.waitUntil === "function") {
        context.waitUntil(processQuestionFlow());
      } else {
        await processQuestionFlow();
      }

      return Response.json(
        { ok: true, mode: "ai_question", ack_sent: ackSent, push_target: Boolean(lastTargetId) },
        { status: 200 }
      );
    }
  }

  // 2-stage flow for image events:
  // 1st message: immediate Reply API acknowledgement BEFORE image download / Base64 / Gemini
  // 2nd message: Push API delivery to userId after 1.画像取得 -> 2.Base64変換 -> 3.Gemini送信 -> 4.GitHub更新
  if (hasImageEvent) {
    const ackSent = await replyLine(
      lastReplyToken,
      "📷 画像を受信しました。AIで読み取り中です…\n（完了後にもう1通で結果をお送りします）",
      accessToken
    );

    const processImageFlow = async (): Promise<void> => {
      let currentStep = "1.画像取得";
      try {
        const refDateStr = getJstTodayStr();
        const capturedItems: CapturedItem[] = [];
        const manualAdds: ClosedDayEntry[] = [];

        for (const ev of events) {
          if (ev?.type !== "message") continue;
          const msg = ev.message || {};
          if (msg.type === "image" && msg.id) {
            currentStep = "1.画像取得";
            const ocrItem = await ocrImageWithGemini(String(msg.id), accessToken, geminiApiKey, refDateStr, geminiModel);
            if (ocrItem.ocrError?.step) currentStep = ocrItem.ocrError.step;
            capturedItems.push(ocrItem);
          } else if (msg.type === "text" && typeof msg.text === "string" && msg.text.trim()) {
            const manualCmd = parseManualClosedDayCommand(msg.text, refDateStr);
            if (manualCmd && !manualCmd.invalid && manualCmd.action === "add") {
              manualAdds.push(...manualCmd.items);
            } else if (!manualCmd && !isBareXUrlOnly(msg.text)) {
              capturedItems.push(classifyTextMessage(msg.text, refDateStr));
            }
          }
        }

        const validItems = capturedItems.filter((it) => !it.ocrError);
        if (validItems.length === 0) {
          const firstErr = capturedItems.find((it) => it.ocrError)?.ocrError;
          const errLines = [
            `⚠️ 画像のAI読取に失敗しました (HTTP ${firstErr?.status ?? 500})。`,
            `【失敗ステップ】${firstErr?.step || currentStep}`,
            `【原因】${firstErr?.reason || "不明なエラー"}`,
          ];
          if (firstErr?.triedModels && firstErr.triedModels.length > 0) {
            errLines.push(`【試行モデル】${firstErr.triedModels.join(" → ")}`);
          }
          if (firstErr?.detail) {
            errLines.push(`【詳細】${firstErr.detail}`);
          }
          errLines.push("※ 履歴の汚染を防ぐためクラウド更新はスキップしました。");
          await pushLine(lastTargetId, errLines.join("\n"), accessToken);
          return;
        }

        currentStep = "4.GitHub更新";
        const detectedSource: CapturedSource = validItems.some((it) => it.source === "x") ? "x" : "line";
        const combinedText = validItems.map((it) => it.text).join("\n---\n");
        const allClosedDays = dedupeClosedEntries([
          ...validItems.flatMap((it) => it.closedDays),
          ...manualAdds,
        ]);
        const closedPayload: ClosedDayDispatchPayload | null =
          allClosedDays.length > 0 ? { action: "add", items: allClosedDays } : null;

        const mode = detectedSource === "x" ? "x_and_update" : "line_and_update";
        const dispatched = await dispatchGithubUpdate(
          mode,
          detectedSource === "line" ? combinedText : "",
          detectedSource === "x" ? combinedText : "",
          closedPayload,
          env
        );

        const preview = combinedText.length > 350 ? `${combinedText.slice(0, 350)}…` : combinedText;
        const isManager = /(?:ナスノ|bugten_maruhan|白軍手|全身全霊|ﾄﾞｽｺｲ)/.test(combinedText);
        const isAnalyst = /(?:ナスP|nasp_kyk|仕掛け考察|結果振り返り|ポスト解析)/.test(combinedText);
        const usedModel = validItems.find((it) => it.ocrModel)?.ocrModel;
        const modelTag = usedModel ? `（AI: ${usedModel}）` : "";
        const xRoleLine = isManager
          ? "🍆 ナスノ店長（@bugten_maruhan）投稿を検知しました！"
          : isAnalyst
            ? "🐦 ナスP（@nasp_kyk）考察投稿を検知しました！"
            : "（参考X投稿として記録）";
        const header =
          detectedSource === "x"
            ? `✅ 参考X画像として取り込みました！${modelTag}\n${xRoleLine}`
            : `✅ 公式LINE画像として取り込みました！${modelTag}`;
        const closedNotice =
          allClosedDays.length > 0
            ? `\n🗓️ 店休日も自動検知し登録します：${allClosedDays.map((e) => formatDateWithDow(e.date)).join("・")}`
            : "";
        const resultMsg = dispatched.ok
          ? `${header}${closedNotice}\nクラウドで期待度と狙い台を再計算中です（約60〜120秒後にダッシュボードへ反映されます）。\n\n【取り込み内容】\n${preview}`
          : formatDispatchErrorReply(
              "【失敗ステップ】4.GitHub更新 — クラウド起動に失敗しました",
              dispatched,
              preview
            );
        await pushLine(lastTargetId, resultMsg, accessToken);
      } catch (err) {
        const errText = formatCaughtError(err);
        console.error(`[line-webhook] Image background flow exception at ${currentStep}: ${errText}`);
        await pushLine(
          lastTargetId,
          `⚠️ 画像処理中に予期しないエラーが発生しました。\n【失敗ステップ】${currentStep}\n【詳細】${errText.slice(0, 300)}`,
          accessToken
        );
      }
    };

    if (typeof context.waitUntil === "function") {
      context.waitUntil(processImageFlow());
    } else {
      await processImageFlow();
    }

    return Response.json(
      { ok: true, accepted: true, mode: "image_2stage", ack_sent: ackSent, push_target: Boolean(lastTargetId) },
      { status: 200 }
    );
  }

  let currentStep = "イベント解析";
  try {
    const refDateStr = getJstTodayStr();
    const capturedItems: CapturedItem[] = [];
    const manualAdds: ClosedDayEntry[] = [];
    const manualRemoves: ClosedDayEntry[] = [];
    const memoItems: string[] = [];
    let manualInvalid = false;
    let bareUrlSkipped = false;

    for (const ev of events) {
      if (ev?.type !== "message") continue;
      if (ev.replyToken) lastReplyToken = ev.replyToken;
      const target = ev?.source?.userId || ev?.source?.groupId || ev?.source?.roomId || "";
      if (target) lastTargetId = target;

      const msg = ev.message || {};
      if (msg.type === "text" && typeof msg.text === "string" && msg.text.trim()) {
        currentStep = "テキスト解析";
        const memo = parseMemoCommand(msg.text);
        if (memo) {
          memoItems.push(memo);
          continue;
        }
        const manualCmd = parseManualClosedDayCommand(msg.text, refDateStr);
        if (manualCmd) {
          if (manualCmd.invalid) {
            manualInvalid = true;
          } else if (manualCmd.action === "remove") {
            manualRemoves.push(...manualCmd.items);
          } else {
            manualAdds.push(...manualCmd.items);
          }
          continue;
        }
        if (isBareXUrlOnly(msg.text)) {
          bareUrlSkipped = true;
          continue;
        }
        capturedItems.push(classifyTextMessage(msg.text, refDateStr));
      }
    }

    // Case 0: Pure user strategy memo save ("メモ：...")
    if (capturedItems.length === 0 && memoItems.length > 0 && manualAdds.length === 0 && manualRemoves.length === 0) {
      currentStep = "4.GitHub更新";
      const combinedMemo = memoItems.join(" / ");
      const dispatched = await dispatchGithubUpdate("save_note", "", "", null, env, `[line] ${combinedMemo}`);
      const preview = combinedMemo.length > 260 ? `${combinedMemo.slice(0, 260)}…` : combinedMemo;
      const replyMsg = dispatched.ok
        ? `📝 考察メモをクラウドへ保存しました！\n次回以降の予想再計算およびAI作戦会議の参考コンテキストに反映されます（約30〜60秒後にダッシュボードへ反映）。\n\n【保存メモ】\n${preview}`
        : formatDispatchErrorReply("考察メモを受信しましたがクラウド保存に失敗しました", dispatched, preview);
      await sendLineMessage(lastReplyToken, lastTargetId, replyMsg, accessToken);
      return Response.json(
        { ok: true, mode: "save_note", dispatched: dispatched.ok, dispatch_status: dispatched.status },
        { status: 200 }
      );
    }

    // Case 1: Pure manual closed-day registration or removal
    if (capturedItems.length === 0 && (manualAdds.length > 0 || manualRemoves.length > 0 || manualInvalid)) {
      if (manualInvalid && manualAdds.length === 0 && manualRemoves.length === 0) {
        await sendLineMessage(
          lastReplyToken,
          lastTargetId,
          "⚠️ 店休日の日付を読み取れませんでした。\n以下のように送信してください：\n・店休日: 2026-12-16\n・店休日: 12/16\n・店休日: 12/16, 12/23\n（解除する場合：店休日削除: 12/16）",
          accessToken
        );
        return Response.json({ ok: true, manual_closed_invalid: true }, { status: 200 });
      }

      currentStep = "4.GitHub更新";
      const isRemove = manualRemoves.length > 0 && manualAdds.length === 0;
      const targetEntries = dedupeClosedEntries(isRemove ? manualRemoves : manualAdds);
      const closedPayload: ClosedDayDispatchPayload = {
        action: isRemove ? "remove" : "add",
        items: targetEntries,
      };
      const dispatched = await dispatchGithubUpdate("closed_day_only", "", "", closedPayload, env);

      const dateLines = targetEntries.map((e) => `・${formatDateWithDow(e.date)}（${e.reason}）`).join("\n");
      const verb = isRemove ? "解除" : "登録";
      const replyMsg = dispatched.ok
        ? `🗓️ 店休日を${verb}しました！\n${dateLines}\n\nクラウドへ即座に反映中です（約30〜60秒後にダッシュボードと自動取得設定へ反映されます）。`
        : formatDispatchErrorReply(
            `店休日（${targetEntries.map((e) => e.date).join(", ")}）を受信しましたがクラウド起動に失敗しました`,
            dispatched
          );
      await sendLineMessage(lastReplyToken, lastTargetId, replyMsg, accessToken);

      return Response.json(
        {
          ok: true,
          mode: "closed_day_only",
          action: closedPayload.action,
          closed_days: targetEntries.map((e) => e.date),
          dispatched: dispatched.ok,
          dispatch_status: dispatched.status,
          dispatch_reason: dispatched.reason,
        },
        { status: 200 }
      );
    }

    // Case 2: Nothing actionable
    if (capturedItems.length === 0) {
      const helpMsg = bareUrlSkipped
        ? "ℹ️ XのURL単体からは投稿本文を取得できません。\nXの投稿画面の「スクリーンショット」または「本文テキストをコピー」してそのまま送ってください！"
        : "公式LINEまたは参考X（@bugten_maruhan / @nasp_kyk）のテキスト・画像を転送してください。\n・AIへ質問/相談：「？明日の狙い台は？」「相談：キンハナとマイジャグどう？」\n・考察メモ保存：「メモ：昨日は円島が強かった」\n・店休日登録：「店休日: 12/16」";
      await sendLineMessage(lastReplyToken, lastTargetId, helpMsg, accessToken);
      return Response.json({ ok: true, ignored: true, bare_url: bareUrlSkipped }, { status: 200 });
    }

    // Case 3: Normal LINE/X text ingestion + parallel auto-detected (or co-sent manual) closed days
    currentStep = "4.GitHub更新";
    const detectedSource: CapturedSource = capturedItems.some((it) => it.source === "x") ? "x" : "line";
    const combinedText = capturedItems.map((it) => it.text).join("\n---\n");
    const allClosedDays = dedupeClosedEntries([
      ...capturedItems.flatMap((it) => it.closedDays),
      ...manualAdds,
    ]);
    const closedPayload: ClosedDayDispatchPayload | null =
      allClosedDays.length > 0 ? { action: "add", items: allClosedDays } : null;

    const mode = detectedSource === "x" ? "x_and_update" : "line_and_update";
    const dispatched = await dispatchGithubUpdate(
      mode,
      detectedSource === "line" ? combinedText : "",
      detectedSource === "x" ? combinedText : "",
      closedPayload,
      env
    );

    const preview = combinedText.length > 350 ? `${combinedText.slice(0, 350)}…` : combinedText;
    const isManager = /(?:ナスノ|bugten_maruhan|白軍手|全身全霊|ﾄﾞｽｺｲ)/.test(combinedText);
    const isAnalyst = /(?:ナスP|nasp_kyk|仕掛け考察|結果振り返り|ポスト解析)/.test(combinedText);
    const xRoleLine = isManager
      ? "🍆 ナスノ店長（@bugten_maruhan）投稿を検知しました！"
      : isAnalyst
        ? "🐦 ナスP（@nasp_kyk）考察投稿を検知しました！"
        : "（参考X投稿として記録）";
    const header =
      detectedSource === "x"
        ? `✅ 参考X投稿として取り込みました！\n${xRoleLine}`
        : "✅ 公式LINE情報として取り込みました！";
    const closedNotice =
      allClosedDays.length > 0
        ? `\n🗓️ 店休日も自動検知し登録します：${allClosedDays.map((e) => formatDateWithDow(e.date)).join("・")}`
        : "";
    const replyMsg = dispatched.ok
      ? `${header}${closedNotice}\nクラウドで期待度と狙い台を再計算中です（約60〜90秒後にダッシュボードへ反映されます）。\n\n【取り込み内容】\n${preview}`
      : formatDispatchErrorReply("受信しましたがクラウド起動に失敗しました", dispatched, preview);
    await sendLineMessage(lastReplyToken, lastTargetId, replyMsg, accessToken);

    return Response.json(
      {
        ok: true,
        source: detectedSource,
        dispatched: dispatched.ok,
        dispatch_status: dispatched.status,
        dispatch_reason: dispatched.reason,
        chars: combinedText.length,
        closed_days_detected: allClosedDays.map((e) => e.date),
      },
      { status: 200 }
    );
  } catch (err) {
    const errText = formatCaughtError(err);
    console.error(`[line-webhook] Unhandled exception at ${currentStep}: ${errText}`);
    await sendLineMessage(
      lastReplyToken,
      lastTargetId,
      `⚠️ 処理中にエラーが発生しました。\n【失敗ステップ】${currentStep}\n【詳細】${errText.slice(0, 300)}`,
      accessToken
    );
    return Response.json(
      { ok: false, step: currentStep, error: errText },
      { status: 200 }
    );
  }
}

export async function onRequest(): Promise<Response> {
  return Response.json({ ok: false, message: "Method Not Allowed" }, { status: 405 });
}
