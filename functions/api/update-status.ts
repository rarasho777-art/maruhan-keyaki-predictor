interface StatusEnv {
  GITHUB_TOKEN?: string;
  GITHUB_REPO?: string;
}

interface PagesContext {
  request: Request;
  env: StatusEnv;
}

const DEFAULT_GITHUB_REPO = "rarasho777-art/maruhan-keyaki-predictor";

function normalizeRepo(raw?: string): string {
  const cleaned = (raw || "")
    .trim()
    .replace(/^https?:\/\/github\.com\//i, "")
    .replace(/\.git$/i, "")
    .replace(/^\/+|\/+$/g, "");
  return cleaned || DEFAULT_GITHUB_REPO;
}

export async function onRequestGet(context: PagesContext): Promise<Response> {
  const { env } = context;
  const ghToken = (env.GITHUB_TOKEN || "").trim();
  const ghRepo = normalizeRepo(env.GITHUB_REPO);

  if (!ghToken) {
    return Response.json(
      {
        ok: true,
        configured: false,
        missing_env: ["GITHUB_TOKEN"],
        repo: ghRepo,
        message: "Cloudflare Pages の環境変数 GITHUB_TOKEN が未設定です（Settings > Environment variables の Production に設定後、再デプロイしてください）。",
        runs: [],
      },
      { status: 200, headers: { "cache-control": "no-store" } }
    );
  }

  const runsUrl = `https://api.github.com/repos/${ghRepo}/actions/workflows/daily-predict.yml/runs?per_page=3`;
  try {
    const resp = await fetch(runsUrl, {
      headers: {
        Authorization: `Bearer ${ghToken}`,
        Accept: "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "maruhan-keyaki-cf-pages",
      },
    });

    if (!resp.ok) {
      const rawErr = await resp.text().catch(() => "");
      let apiMsg = "";
      try {
        const parsed = JSON.parse(rawErr) as { message?: string };
        apiMsg = parsed?.message || "";
      } catch {
        apiMsg = rawErr.replace(/\s+/g, " ").trim();
      }
      const message =
        resp.status === 401
          ? "GITHUB_TOKEN が無効または期限切れです（環境変数を確認してください）。"
          : resp.status === 403
            ? "GITHUB_TOKEN に Actions 読み取り権限がありません。"
            : resp.status === 404
              ? `リポジトリ（${ghRepo}）または daily-predict.yml が見つかりません。`
              : `GitHub Actions 状況取得エラー (HTTP ${resp.status}): ${apiMsg.slice(0, 160)}`;
      return Response.json(
        { ok: false, configured: true, status: resp.status, repo: ghRepo, message, detail: apiMsg.slice(0, 160) },
        { status: 502, headers: { "cache-control": "no-store" } }
      );
    }

    const data = (await resp.json()) as { workflow_runs?: Array<Record<string, unknown>> };
    const runs = (data?.workflow_runs || []).map((r) => ({
      id: r.id,
      status: r.status,
      conclusion: r.conclusion,
      event: r.event,
      created_at: r.created_at,
      updated_at: r.updated_at,
    }));

    return Response.json(
      { ok: true, configured: true, repo: ghRepo, runs },
      { status: 200, headers: { "cache-control": "no-store" } }
    );
  } catch (err) {
    const msg = err instanceof Error ? err.message : String(err);
    return Response.json(
      { ok: false, configured: true, status: 502, repo: ghRepo, message: `GitHub API 通信エラー: ${msg.slice(0, 160)}` },
      { status: 502, headers: { "cache-control": "no-store" } }
    );
  }
}

export async function onRequest(): Promise<Response> {
  return Response.json({ ok: false, message: "Method Not Allowed" }, { status: 405, headers: { "cache-control": "no-store" } });
}
