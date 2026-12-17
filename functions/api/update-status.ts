interface StatusEnv {
  GITHUB_TOKEN?: string;
  GITHUB_REPO?: string;
}

interface PagesContext {
  request: Request;
  env: StatusEnv;
}

export async function onRequestGet(context: PagesContext): Promise<Response> {
  const { env } = context;
  const ghToken = env.GITHUB_TOKEN;
  const ghRepo = env.GITHUB_REPO;

  if (!ghToken || !ghRepo) {
    return Response.json(
      { ok: true, configured: false, runs: [] },
      { status: 200, headers: { "cache-control": "no-store" } }
    );
  }

  const runsUrl = `https://api.github.com/repos/${ghRepo}/actions/workflows/daily-predict.yml/runs?per_page=3`;
  const resp = await fetch(runsUrl, {
    headers: {
      Authorization: `Bearer ${ghToken}`,
      Accept: "application/vnd.github+json",
      "X-GitHub-Api-Version": "2022-11-28",
      "User-Agent": "maruhan-keyaki-cf-pages",
    },
  });

  if (!resp.ok) {
    return Response.json(
      { ok: false, configured: true, status: resp.status },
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
    { ok: true, configured: true, runs },
    { status: 200, headers: { "cache-control": "no-store" } }
  );
}

export async function onRequest(): Promise<Response> {
  return Response.json({ ok: false, message: "Method Not Allowed" }, { status: 405 });
}
