interface TriggerEnv {
  GITHUB_TOKEN?: string;
  GITHUB_REPO?: string;
  GITHUB_BRANCH?: string;
}

interface PagesContext {
  request: Request;
  env: TriggerEnv;
}

function encodeWorkflowInputB64(text: string, maxChars: number): string {
  const cleaned = text.replace(/\0/g, "").replace(/\r\n?/g, "\n").trim().slice(0, maxChars);
  if (!cleaned) return "";
  const bytes = new TextEncoder().encode(cleaned);
  const chunks: string[] = [];
  const chunkSize = 3072;
  for (let i = 0; i < bytes.length; i += chunkSize) {
    const end = Math.min(i + chunkSize, bytes.length);
    let binary = "";
    for (let j = i; j < end; j++) {
      binary += String.fromCharCode(bytes[j]);
    }
    chunks.push(btoa(binary));
  }
  return `b64:${chunks.join("")}`;
}

const DEFAULT_GITHUB_REPO = "rarasho777-art/maruhan-keyaki-predictor";
const GITHUB_TIMEOUT_MS = 12000;

function normalizeRepo(raw?: string): string {
  const cleaned = (raw || "")
    .trim()
    .replace(/^https?:\/\/github\.com\//i, "")
    .replace(/\.git$/i, "")
    .replace(/^\/+|\/+$/g, "");
  return cleaned || DEFAULT_GITHUB_REPO;
}

async function fetchWithTimeout(url: string, init: RequestInit, timeoutMs = GITHUB_TIMEOUT_MS): Promise<Response> {
  let timerId: ReturnType<typeof setTimeout> | undefined;
  const timeoutPromise = new Promise<never>((_, reject) => {
    timerId = setTimeout(() => {
      const err = new Error(`GitHub API timed out after ${timeoutMs}ms`);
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

function classifyGithubError(status: number, ghRepo: string, ghBranch: string, apiMsg: string): string {
  if (status === 401) {
    return "GITHUB_TOKEN が無効または期限切れです（Cloudflare Pages の環境変数 GITHUB_TOKEN を再確認してください）。";
  }
  if (status === 403) {
    return "GITHUB_TOKEN の権限不足です（Fine-grained PAT は Actions: Read and write / Contents: Read and write、Classic PAT は repo + workflow 権限が必要です）。";
  }
  if (status === 404) {
    return `GitHubリポジトリ（${ghRepo}）または daily-predict.yml / ブランチ（${ghBranch}）が見つかりません（GITHUB_REPO 設定とトークンの対象リポジトリ許可を確認してください）。`;
  }
  if (status === 422) {
    return `ワークフロー入力エラー (HTTP 422): ${apiMsg || "daily-predict.yml の inputs 定義を確認してください。"}`;
  }
  if (status === 429) {
    return "GitHub API のレート制限に達しました。少し時間をおいて再試行してください。";
  }
  if (status >= 500) {
    return `GitHub Actions 側の一時障害または混雑です (HTTP ${status})。少し時間をおいて再試行してください。`;
  }
  return `GitHub Actions起動エラー (HTTP ${status}): ${apiMsg || "不明なエラー"}`;
}

export async function onRequestPost(context: PagesContext): Promise<Response> {
  const { request, env } = context;
  const ghToken = (env.GITHUB_TOKEN || "").trim();
  const ghRepo = normalizeRepo(env.GITHUB_REPO);
  const ghBranch = (env.GITHUB_BRANCH || "main").trim() || "main";

  if (!ghToken) {
    return Response.json(
      {
        ok: false,
        not_configured: true,
        missing_env: ["GITHUB_TOKEN"],
        repo: ghRepo,
        message:
          "Cloudflare Pages の環境変数 GITHUB_TOKEN が未設定です（Settings > Environment variables の Production に設定し、再デプロイしてください）。",
      },
      { status: 503, headers: { "cache-control": "no-store" } }
    );
  }

  const body = (await request.json().catch(() => ({}))) as {
    mode?: string;
    line_text?: string;
    x_text?: string;
    closed_days?: string;
    note_text?: string;
  };
  const mode =
    body?.mode === "line_and_update"
      ? "line_and_update"
      : body?.mode === "x_and_update"
        ? "x_and_update"
        : body?.mode === "closed_day_only"
          ? "closed_day_only"
          : body?.mode === "save_note"
            ? "save_note"
            : "update";
  const lineText = typeof body?.line_text === "string" ? body.line_text.trim().slice(0, 4000) : "";
  const xText = typeof body?.x_text === "string" ? body.x_text.trim().slice(0, 4000) : "";
  const closedDays = typeof body?.closed_days === "string" ? body.closed_days.trim().slice(0, 2000) : "";
  const noteText = typeof body?.note_text === "string" ? body.note_text.trim().slice(0, 1800) : "";

  if (mode === "line_and_update" && !lineText) {
    return Response.json(
      { ok: false, message: "公式LINEの文面を入力してください。" },
      { status: 400, headers: { "cache-control": "no-store" } }
    );
  }
  if (mode === "x_and_update" && !xText) {
    return Response.json(
      { ok: false, message: "参考X（@bugten_maruhan / @nasp_kyk）の投稿文面を入力してください。" },
      { status: 400, headers: { "cache-control": "no-store" } }
    );
  }
  if (mode === "closed_day_only" && !closedDays) {
    return Response.json(
      { ok: false, message: "登録する店休日を指定してください。" },
      { status: 400, headers: { "cache-control": "no-store" } }
    );
  }
  if (mode === "save_note" && !noteText) {
    return Response.json(
      { ok: false, message: "保存する考察メモを入力してください。" },
      { status: 400, headers: { "cache-control": "no-store" } }
    );
  }

  let prevRunId: number | null = null;
  try {
    // Gentle anti-spam guard: avoid overlapping runs or back-to-back min-repo fetches within 3 minutes
    const runsResp = await fetchWithTimeout(
      `https://api.github.com/repos/${ghRepo}/actions/workflows/daily-predict.yml/runs?per_page=1`,
      {
        headers: {
          Authorization: `Bearer ${ghToken}`,
          Accept: "application/vnd.github+json",
          "X-GitHub-Api-Version": "2022-11-28",
          "User-Agent": "maruhan-keyaki-cf-pages",
        },
      },
      6000
    ).catch(() => null);

    if (runsResp && runsResp.ok) {
      const runsData = (await runsResp.json().catch(() => ({}))) as {
        workflow_runs?: Array<{ id?: number; status?: string; updated_at?: string; created_at?: string }>;
      };
      const latest = (runsData?.workflow_runs || [])[0];
      if (latest) {
        if (typeof latest.id === "number") prevRunId = latest.id;
        if (latest.status === "queued" || latest.status === "in_progress") {
          return Response.json(
            {
              ok: false,
              already_running: true,
              latest_run_id: latest.id,
              message: "現在クラウド更新を実行中です。完了まで30〜90秒お待ちください。",
            },
            { status: 429, headers: { "cache-control": "no-store" } }
          );
        }
        const ageSec = (Date.now() - Date.parse(latest.updated_at || latest.created_at || "")) / 1000;
        if (mode === "update" && Number.isFinite(ageSec) && ageSec < 180) {
          return Response.json(
            {
              ok: false,
              cooldown: true,
              message: `直近${Math.round(ageSec)}秒前に更新済みです（サーバー負荷配慮のため3分間隔をあけて実行してください）。`,
            },
            { status: 429, headers: { "cache-control": "no-store" } }
          );
        }
      }
    }

    const dispatchUrl = `https://api.github.com/repos/${ghRepo}/actions/workflows/daily-predict.yml/dispatches`;
    const resp = await fetchWithTimeout(dispatchUrl, {
      method: "POST",
      headers: {
        Authorization: `Bearer ${ghToken}`,
        Accept: "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "Content-Type": "application/json",
        "User-Agent": "maruhan-keyaki-cf-pages",
      },
      body: JSON.stringify({
        ref: ghBranch,
        inputs: {
          mode,
          line_text: encodeWorkflowInputB64(lineText, 2400),
          x_text: encodeWorkflowInputB64(xText, 2400),
          closed_days: encodeWorkflowInputB64(closedDays, 1500),
          user_note: encodeWorkflowInputB64(noteText ? `[dashboard] ${noteText}` : "", 1800),
        },
      }),
    });

    if (resp.status === 204) {
      return Response.json(
        {
          ok: true,
          mode,
          repo: ghRepo,
          prev_run_id: prevRunId,
          dispatched_at: new Date().toISOString(),
          message:
            mode === "line_and_update"
              ? "公式LINE文面の反映＋最新データ更新をクラウドで開始しました（約60〜120秒後に自動反映されます）。"
              : mode === "x_and_update"
                ? "参考X投稿の反映＋最新データ更新をクラウドで開始しました（約60〜120秒後に自動反映されます）。"
                : mode === "closed_day_only"
                  ? "店休日の登録＆ダッシュボード更新をクラウドで開始しました（約30〜60秒後に自動反映されます）。"
                  : mode === "save_note"
                    ? "📌 考察メモのクラウド保存＆次回予想への反映を開始しました（約30〜60秒後にダッシュボードへ反映されます）。"
                    : "みんレポ最新データの取得＆再予想をクラウドで開始しました（約60〜120秒後に自動反映されます）。",
        },
        { status: 200, headers: { "cache-control": "no-store" } }
      );
    }

    const rawErr = await resp.text().catch(() => "");
    let apiMsg = "";
    try {
      const parsed = JSON.parse(rawErr) as { message?: string };
      apiMsg = parsed?.message || "";
    } catch {
      apiMsg = rawErr.replace(/\s+/g, " ").trim();
    }
    return Response.json(
      {
        ok: false,
        status: resp.status,
        repo: ghRepo,
        detail: apiMsg.slice(0, 200),
        message: classifyGithubError(resp.status, ghRepo, ghBranch, apiMsg.slice(0, 200)),
      },
      { status: 502, headers: { "cache-control": "no-store" } }
    );
  } catch (err) {
    const isTimeout = err instanceof Error && err.name === "TimeoutError";
    const msg = err instanceof Error ? err.message : String(err);
    return Response.json(
      {
        ok: false,
        status: isTimeout ? 504 : 502,
        detail: msg.slice(0, 200),
        message: isTimeout
          ? "GitHub Actions API への接続がタイムアウトしました。電波状況を確認して再試行してください。"
          : `GitHub Actions API との通信に失敗しました: ${msg.slice(0, 160)}`,
      },
      { status: isTimeout ? 504 : 502, headers: { "cache-control": "no-store" } }
    );
  }
}

export async function onRequest(): Promise<Response> {
  return Response.json({ ok: false, message: "Method Not Allowed" }, { status: 405, headers: { "cache-control": "no-store" } });
}
