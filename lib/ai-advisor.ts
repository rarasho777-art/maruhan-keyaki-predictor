// Shared AI Strategy Advisor engine used by both:
// - functions/api/discuss.ts (Web dashboard chat, behind _middleware.ts passcode auth)
// - functions/api/line-webhook.ts (LINE Bot "? / ？ / 相談： / 質問：" question mode)

export interface AdvisorEnv {
  GEMINI_API_KEY?: string;
  GEMINI_MODEL?: string;
  GITHUB_TOKEN?: string;
  GITHUB_REPO?: string;
  GITHUB_BRANCH?: string;
  ASSETS?: {
    fetch: (input: RequestInfo | URL, init?: RequestInit) => Promise<Response>;
  };
}

export interface ChatTurn {
  role: "user" | "assistant";
  text: string;
}

export interface AdvisorRequest {
  question: string;
  history?: ChatTurn[];
  channel: "dashboard" | "line";
  requestUrl: string;
}

export interface AdvisorResponse {
  ok: boolean;
  status: number;
  answer?: string;
  model?: string;
  reason?: string;
  detail?: string;
  triedModels?: string[];
  contextSummary?: {
    target_date?: string;
    hall_latest_date?: string;
    x_latest_posted_at?: string;
    line_latest_sent_at?: string;
    notes_count: number;
    source: "assets" | "github" | "minimal";
  };
}

const DEFAULT_ADVISOR_MODELS = ["gemini-3.5-flash-lite", "gemini-2.5-flash"];
const ADVISOR_TIMEOUT_MS = 22000;
const ADVISOR_TOTAL_BUDGET_MS = 25000;
const CONTEXT_FETCH_TIMEOUT_MS = 3500;

async function fetchWithTimeout(
  url: string,
  init: RequestInit,
  timeoutMs: number,
  label: string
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

function decodeBase64Utf8(b64: string): string {
  const clean = b64.replace(/\s+/g, "");
  if (!clean) return "";
  const binary = atob(clean);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return new TextDecoder("utf-8").decode(bytes);
}

async function fetchGithubFileText(path: string, env: AdvisorEnv, timeoutMs = CONTEXT_FETCH_TIMEOUT_MS): Promise<string | null> {
  const ghToken = (env.GITHUB_TOKEN || "").trim();
  const ghRepo =
    (env.GITHUB_REPO || "")
      .trim()
      .replace(/^https?:\/\/github\.com\//i, "")
      .replace(/\.git$/i, "")
      .replace(/^\/+|\/+$/g, "") || "rarasho777-art/maruhan-keyaki-predictor";
  const ghBranch = (env.GITHUB_BRANCH || "main").trim() || "main";
  if (!ghToken) return null;

  try {
    const url = `https://api.github.com/repos/${ghRepo}/contents/${path}?ref=${encodeURIComponent(ghBranch)}`;
    const resp = await fetchWithTimeout(
      url,
      {
        headers: {
          Authorization: `Bearer ${ghToken}`,
          Accept: "application/vnd.github+json",
          "X-GitHub-Api-Version": "2022-11-28",
          "User-Agent": "maruhan-keyaki-ai-advisor",
        },
      },
      timeoutMs,
      `GitHub(${path})`
    );
    if (!resp.ok) return null;
    const data = (await resp.json().catch(() => null)) as { content?: string; encoding?: string } | null;
    if (!data?.content) return null;
    return data.encoding === "base64" ? decodeBase64Utf8(data.content) : String(data.content);
  } catch {
    return null;
  }
}

function parseUserNotesText(raw: string): Array<{ created_at: string; source: string; text: string }> {
  const notes: Array<{ created_at: string; source: string; text: string }> = [];
  for (const rawLine of raw.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith("#")) continue;
    const m = line.match(/^\[(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2})\]\s+\[([^\]]+)\]\s+(.+)$/);
    if (m) {
      notes.push({ created_at: m[1], source: m[2], text: m[3].trim() });
    } else {
      notes.push({ created_at: "", source: "note", text: line });
    }
  }
  return notes.slice(-20).reverse();
}

async function loadAdvisorContext(
  requestUrl: string,
  env: AdvisorEnv
): Promise<{ contextObj: Record<string, unknown>; source: "assets" | "github" | "minimal" }> {
  let contextObj: Record<string, unknown> | null = null;
  let source: "assets" | "github" | "minimal" = "minimal";

  // 1. Fast edge asset read: web/ai_context.json (built from latest_analysis + latest_day_expectation + latest_unit_analysis + closed_days + user_notes)
  if (env.ASSETS && typeof env.ASSETS.fetch === "function") {
    try {
      const assetUrl = new URL("/ai_context.json", requestUrl);
      const resp = await env.ASSETS.fetch(new Request(assetUrl.toString()));
      if (resp.ok) {
        const parsed = (await resp.json().catch(() => null)) as Record<string, unknown> | null;
        if (parsed && typeof parsed === "object") {
          contextObj = parsed;
          source = "assets";
        }
      }
    } catch (err) {
      console.error(`[ai-advisor] ASSETS fetch failed: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  // 2. Fallback: fetch web/ai_context.json (or raw data/*.json) from GitHub API
  if (!contextObj) {
    const ghAiCtx = await fetchGithubFileText("web/ai_context.json", env);
    if (ghAiCtx) {
      try {
        contextObj = JSON.parse(ghAiCtx) as Record<string, unknown>;
        source = "github";
      } catch {
        // continue to raw JSON fallback
      }
    }
  }

  if (!contextObj) {
    const [anRaw, deRaw, cdRaw, notesRaw] = await Promise.all([
      fetchGithubFileText("data/latest_analysis.json", env),
      fetchGithubFileText("data/latest_day_expectation.json", env),
      fetchGithubFileText("data/closed_days.json", env),
      fetchGithubFileText("data/user_notes.txt", env),
    ]);
    const fallback: Record<string, unknown> = {};
    if (anRaw) {
      try {
        const an = JSON.parse(anRaw) as Record<string, unknown>;
        fallback.target_date = an.target_date;
        fallback.target_dow = an.target_dow;
        fallback.day_assessment = an.day_assessment;
        fallback.top_machines = an.top_machines;
        fallback.matsu_ranking = Array.isArray(an.matsu_ranking) ? an.matsu_ranking.slice(0, 5) : [];
        fallback.x_summary = an.x_summary;
        fallback.recent_daily = Array.isArray(an.recent_daily) ? an.recent_daily.slice(0, 14) : [];
      } catch {}
    }
    if (deRaw) {
      try {
        const de = JSON.parse(deRaw) as Record<string, unknown>;
        fallback.today_judgement = de.today_judgement;
        fallback.forecast_7d = de.forecast_7d;
        fallback.latest_line_messages = de.latest_line_messages;
      } catch {}
    }
    if (cdRaw) {
      try {
        const cd = JSON.parse(cdRaw) as { closed_days?: unknown[] };
        fallback.closed_days = cd.closed_days || [];
      } catch {}
    }
    if (notesRaw) {
      fallback.user_notes = parseUserNotesText(notesRaw);
    }
    if (Object.keys(fallback).length > 0) {
      contextObj = fallback;
      source = "github";
    }
  }

  // Always try to overlay freshest data/user_notes.txt from GitHub if available (fast 2s timeout)
  if (contextObj && env.GITHUB_TOKEN) {
    const freshNotesRaw = await fetchGithubFileText("data/user_notes.txt", env, 2000);
    if (freshNotesRaw) {
      const parsedNotes = parseUserNotesText(freshNotesRaw);
      if (parsedNotes.length > 0) {
        contextObj.user_notes = parsedNotes;
      }
    }
  }

  return { contextObj: contextObj || {}, source };
}

function buildSystemInstruction(contextObj: Record<string, unknown>, channel: "dashboard" | "line"): string {
  const compactJson = JSON.stringify(contextObj).slice(0, 80000);
  const lengthRule =
    channel === "line"
      ? "・LINEで読みやすいよう、結論ファーストで簡潔に（目安400〜850文字程度・箇条書き中心）まとめてください。"
      : "・スマホ画面でも見やすいよう、結論→根拠（数値・台番・示唆）→立ち回り/注意点の見出しと箇条書きで分かりやすく整理してください。";

  return [
    "あなたはパチスロ店『マルハン水戸けやき台店』専門の超実践的データ分析・立ち回り参謀AIです。",
    "蓄積データ（みんレポ実測、対象機種：機種名に『ハナハナ』または『ジャグラー』を含む全設置機種、参考X @bugten_maruhan［ナスノ店長］ / @nasp_kyk［ナスP考察］、公式LINE、店休日、ユーザー考察メモ）をもとに、ユーザーの質問や仮説に対して論理的かつ実践的に回答してください。",
    "",
    "【店舗特有の注目傾向（実測データで検証しながら活用）】",
    "・旧イベント日：1のつく日・7のつく日（特に7のつく日＝全身全霊・全台系＋ベースUP）、月日ゾロ目、12月29日周年。",
    "・その他注目日：5のつく日（ジャグラー示唆・並び注目）、4のつく日（相撲デザイン・4台並び注目）。",
    "・機種ごとの小役逆算モデル（キングハナハナ9枚ベル／ニューキングV8枚ベル／ドラゴン閃光9枚ベル／スターハナハナ8枚ベル／ジャグラー各機種8枚ブドウ）およびREG確率基準を必ず区別して評価してください。",
    "",
    "【回答ルール】",
    "1. 必ず下の【最新データJSON】にある実測数値（期待度スコア、GO/PLAY/CAUTION/SKIP/CLOSED判定、平均差枚、総回転数、REG確率、機種別推計小役確率、連凹み日数、3日累計差枚、台番配置、学習重み、直近の参考X・LINE文言、店休日、ユーザー考察メモ）を根拠として具体的に引用してください。",
    "2. 具体的な台番号（例：512番台）や機種名を挙げる際は、データ上に実在する台番・数値のみを使い、データに無い数値は絶対に捏造しないでください。",
    "3. ユーザーの仮説に対しては、データで裏付けられる点・反証や注意点（例：凹み台偏重バイアス、低稼働放置、BIG先行の誤爆罠、回収日・店休日など）の両面から客観的に評価してください。",
    "4. ユーザー考察メモ（user_notes）に現場観察や仮説が記録されている場合は、それも踏まえてアドバイスに反映してください。",
    "5. データ鮮度（hall_latest_date / units_by_machine / x_latest_posted_at）にタイムラグや店休日がある場合は、その前提も一言添えてください。",
    lengthRule,
    "",
    "【最新データJSON】",
    compactJson,
  ].join("\n");
}

function buildGenerationConfig(cleanModel: string, channel: "dashboard" | "line", includeThinking = true): Record<string, unknown> {
  const cfg: Record<string, unknown> = {
    temperature: 0.35,
    maxOutputTokens: channel === "line" ? 1024 : 1536,
  };
  if (includeThinking) {
    if (/^gemini-3\./i.test(cleanModel)) {
      cfg.thinkingConfig = { thinkingLevel: "minimal" };
    } else if (/^gemini-2\.5-/i.test(cleanModel)) {
      cfg.thinkingConfig = { thinkingBudget: 0 };
    }
  }
  return cfg;
}

function classifyGeminiAdvisorError(status: number, apiMessage: string): string {
  const lower = apiMessage.toLowerCase();
  if (status === 408 || lower.includes("timeout") || lower.includes("timed out")) {
    return `Gemini API 応答タイムアウト（${ADVISOR_TIMEOUT_MS}ms超過）`;
  }
  if (status === 400) {
    if (lower.includes("api key not valid") || lower.includes("api_key_invalid")) {
      return "GEMINI_API_KEY が無効です";
    }
    return "Gemini API リクエストエラー";
  }
  if (status === 401 || status === 403) return "GEMINI_API_KEY 認証・権限エラー";
  if (status === 404) return "指定したGeminiモデルが利用不可です";
  if (status === 429) return "Gemini API レート制限または無料枠上限に達しました";
  if (status >= 500) return "Gemini API 側の一時障害または混雑です";
  return `Gemini API エラー (HTTP ${status})`;
}

async function callGeminiAdvisor(
  model: string,
  geminiApiKey: string,
  systemInstruction: string,
  contents: Array<{ role: "user" | "model"; parts: Array<{ text: string }> }>,
  channel: "dashboard" | "line",
  timeoutMs: number,
  includeThinking = true
): Promise<{ ok: boolean; status: number; model: string; text?: string; apiMessage?: string; retryable: boolean }> {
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
          system_instruction: { parts: [{ text: systemInstruction }] },
          contents,
          generationConfig: buildGenerationConfig(cleanModel, channel, includeThinking),
        }),
      },
      timeoutMs,
      `Gemini(${cleanModel})`
    );
  } catch (err) {
    const isTimeout = err instanceof Error && (err.name === "TimeoutError" || err.name === "AbortError");
    const msg = err instanceof Error ? `${err.name}: ${err.message}` : String(err);
    console.error(`[ai-advisor] Gemini fetch error model=${cleanModel}: ${msg}`);
    return { ok: false, status: isTimeout ? 408 : 503, model: cleanModel, apiMessage: msg.slice(0, 220), retryable: true };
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
    console.error(`[ai-advisor] Gemini HTTP ${resp.status} model=${cleanModel}: ${cleanMsg}`);

    const lower = cleanMsg.toLowerCase();
    if (
      includeThinking &&
      resp.status === 400 &&
      (lower.includes("thinking") || lower.includes("thinkingconfig") || lower.includes("thinkinglevel") || lower.includes("thinkingbudget"))
    ) {
      return callGeminiAdvisor(cleanModel, geminiApiKey, systemInstruction, contents, channel, Math.min(timeoutMs, 15000), false);
    }

    const isInvalidKey = lower.includes("api key not valid") || lower.includes("api_key_invalid");
    const retryable = !isInvalidKey && [404, 429, 500, 502, 503, 504].includes(resp.status);
    return { ok: false, status: resp.status, model: cleanModel, apiMessage: cleanMsg, retryable };
  }

  const data = (await resp.json().catch(() => ({}))) as {
    candidates?: Array<{ content?: { parts?: Array<{ text?: string }> } }>;
  };
  const answer =
    data?.candidates?.[0]?.content?.parts
      ?.map((p) => p.text || "")
      .join("\n")
      .trim() || "";

  if (!answer) {
    return { ok: false, status: 502, model: cleanModel, apiMessage: "Empty model response", retryable: true };
  }
  return { ok: true, status: 200, model: cleanModel, text: answer, retryable: false };
}

export async function askAiAdvisor(req: AdvisorRequest, env: AdvisorEnv): Promise<AdvisorResponse> {
  const question = String(req.question || "").trim().slice(0, 1500);
  if (!question) {
    return { ok: false, status: 400, reason: "質問・考察内容を入力してください。" };
  }

  const geminiApiKey = (env.GEMINI_API_KEY || "").trim();
  if (!geminiApiKey) {
    return {
      ok: false,
      status: 503,
      reason: "Cloudflare Pages の環境変数 GEMINI_API_KEY が未設定です。",
      detail: "Settings > Environment variables（Production）に GEMINI_API_KEY を設定して再デプロイしてください。",
    };
  }

  const { contextObj, source } = await loadAdvisorContext(req.requestUrl, env);
  const df = (contextObj.data_freshness || {}) as Record<string, unknown>;
  const notesArr = Array.isArray(contextObj.user_notes) ? contextObj.user_notes : [];
  const contextSummary = {
    target_date: typeof contextObj.target_date === "string" ? contextObj.target_date : undefined,
    hall_latest_date: typeof df.hall_latest_date === "string" ? df.hall_latest_date : undefined,
    x_latest_posted_at: typeof df.x_latest_posted_at === "string" ? df.x_latest_posted_at : undefined,
    line_latest_sent_at: typeof df.line_latest_sent_at === "string" ? df.line_latest_sent_at : undefined,
    notes_count: notesArr.length,
    source,
  };

  const systemInstruction = buildSystemInstruction(contextObj, req.channel);

  const contents: Array<{ role: "user" | "model"; parts: Array<{ text: string }> }> = [];
  const recentHistory = Array.isArray(req.history) ? req.history.slice(-6) : [];
  for (const turn of recentHistory) {
    const t = String(turn?.text || "").trim().slice(0, 1200);
    if (!t) continue;
    contents.push({
      role: turn.role === "assistant" ? "model" : "user",
      parts: [{ text: t }],
    });
  }
  contents.push({ role: "user", parts: [{ text: question }] });

  const modelQueue: string[] = [];
  const pref = (env.GEMINI_MODEL || "").replace(/^models\//, "").trim();
  if (pref) {
    modelQueue.push(pref);
    const fb = DEFAULT_ADVISOR_MODELS.find((m) => m !== pref);
    if (fb) modelQueue.push(fb);
  } else {
    modelQueue.push(...DEFAULT_ADVISOR_MODELS);
  }

  const triedModels: string[] = [];
  let winner: { model: string; text: string } | null = null;
  let lastFail: { status: number; apiMessage?: string } | null = null;
  const startedAt = Date.now();

  for (const model of modelQueue) {
    const remainingMs = ADVISOR_TOTAL_BUDGET_MS - (Date.now() - startedAt);
    if (triedModels.length > 0 && remainingMs < 2500) break;
    const attemptTimeoutMs = Math.max(2500, Math.min(ADVISOR_TIMEOUT_MS, remainingMs));
    triedModels.push(model);

    const res = await callGeminiAdvisor(model, geminiApiKey, systemInstruction, contents, req.channel, attemptTimeoutMs);
    if (res.ok && res.text) {
      winner = { model: res.model, text: res.text };
      break;
    }
    lastFail = { status: res.status, apiMessage: res.apiMessage };
    if (!res.retryable) break;
  }

  if (!winner) {
    const st = lastFail?.status || 500;
    const apiMsg = lastFail?.apiMessage || "";
    return {
      ok: false,
      status: st,
      reason: classifyGeminiAdvisorError(st, apiMsg),
      detail: apiMsg || undefined,
      triedModels,
      contextSummary,
    };
  }

  return {
    ok: true,
    status: 200,
    answer: winner.text,
    model: winner.model,
    contextSummary,
  };
}
