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

export async function onRequestPost(context: PagesContext): Promise<Response> {
  const { request, env } = context;
  const ghToken = env.GITHUB_TOKEN;
  const ghRepo = env.GITHUB_REPO; // e.g. "rarasho777-art/maruhan-keyaki-predictor"
  const ghBranch = env.GITHUB_BRANCH || "main";

  if (!ghToken || !ghRepo) {
    return Response.json(
      {
        ok: false,
        not_configured: true,
        message: "GitHub連携（GITHUB_TOKEN / GITHUB_REPO）の設定が完了すると、このボタンからクラウド更新できるようになります。",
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

  // Gentle anti-spam guard: avoid overlapping runs or back-to-back min-repo fetches within 3 minutes
  const runsResp = await fetch(
    `https://api.github.com/repos/${ghRepo}/actions/workflows/daily-predict.yml/runs?per_page=1`,
    {
      headers: {
        Authorization: `Bearer ${ghToken}`,
        Accept: "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "maruhan-keyaki-cf-pages",
      },
    }
  ).catch(() => null);

  if (runsResp && runsResp.ok) {
    const runsData = (await runsResp.json().catch(() => ({}))) as {
      workflow_runs?: Array<{ status?: string; updated_at?: string; created_at?: string }>;
    };
    const latest = (runsData?.workflow_runs || [])[0];
    if (latest) {
      if (latest.status === "queued" || latest.status === "in_progress") {
        return Response.json(
          { ok: false, message: "現在クラウド更新を実行中です。完了まで30〜60秒お待ちください。" },
          { status: 429, headers: { "cache-control": "no-store" } }
        );
      }
      const ageSec = (Date.now() - Date.parse(latest.updated_at || latest.created_at || "")) / 1000;
      if (mode === "update" && Number.isFinite(ageSec) && ageSec < 180) {
        return Response.json(
          {
            ok: false,
            message: `直近${Math.round(ageSec)}秒前に更新済みです（サーバー負荷配慮のため3分間隔をあけて実行してください）。`,
          },
          { status: 429, headers: { "cache-control": "no-store" } }
        );
      }
    }
  }

  const dispatchUrl = `https://api.github.com/repos/${ghRepo}/actions/workflows/daily-predict.yml/dispatches`;
  const resp = await fetch(dispatchUrl, {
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
        message:
          mode === "line_and_update"
            ? "公式LINE文面の反映＋最新データ更新をクラウドで開始しました（約60〜90秒後に自動反映されます）。"
            : mode === "x_and_update"
              ? "参考X投稿の反映＋最新データ更新をクラウドで開始しました（約60〜90秒後に自動反映されます）。"
              : mode === "closed_day_only"
                ? "店休日の登録＆ダッシュボード更新をクラウドで開始しました（約30〜45秒後に自動反映されます）。"
                : mode === "save_note"
                  ? "📌 考察メモのクラウド保存＆次回予想への反映を開始しました（約30〜45秒後にダッシュボードへ反映されます）。"
                  : "みんレポ最新データの取得＆再予想をクラウドで開始しました（約60〜120秒後に自動反映されます）。",
      },
      { status: 200, headers: { "cache-control": "no-store" } }
    );
  }

  const errText = await resp.text().catch(() => "");
  return Response.json(
    {
      ok: false,
      status: resp.status,
      message: `GitHub Actions起動エラー (HTTP ${resp.status}): ${errText.slice(0, 200)}`,
    },
    { status: 502, headers: { "cache-control": "no-store" } }
  );
}

export async function onRequest(): Promise<Response> {
  return Response.json({ ok: false, message: "Method Not Allowed" }, { status: 405 });
}
