import { askAiAdvisor, type AdvisorEnv, type ChatTurn } from "../../lib/ai-advisor";

interface PagesContext {
  request: Request;
  env: AdvisorEnv;
}

export async function onRequestPost(context: PagesContext): Promise<Response> {
  const { request, env } = context;

  try {
    const body = (await request.json().catch(() => ({}))) as {
      question?: unknown;
      history?: unknown;
    };

    const question = typeof body?.question === "string" ? body.question.trim() : "";
    if (!question) {
      return Response.json(
        { ok: false, message: "質問または仮説を入力してください。" },
        { status: 400, headers: { "cache-control": "no-store" } }
      );
    }

    const history: ChatTurn[] = [];
    if (Array.isArray(body?.history)) {
      for (const item of body.history.slice(-6)) {
        if (!item || typeof item !== "object") continue;
        const rec = item as { role?: unknown; text?: unknown };
        const role = rec.role === "assistant" ? "assistant" : "user";
        const text = typeof rec.text === "string" ? rec.text.trim() : "";
        if (text) history.push({ role, text });
      }
    }

    const res = await askAiAdvisor(
      {
        question,
        history,
        channel: "dashboard",
        requestUrl: request.url,
      },
      env
    );

    if (!res.ok) {
      return Response.json(
        {
          ok: false,
          status: res.status,
          message: res.reason || `AI考察エラー (HTTP ${res.status})`,
          detail: res.detail,
          tried_models: res.triedModels,
          context_summary: res.contextSummary,
        },
        { status: res.status >= 400 && res.status < 600 ? res.status : 502, headers: { "cache-control": "no-store" } }
      );
    }

    return Response.json(
      {
        ok: true,
        answer: res.answer,
        model: res.model,
        context_summary: res.contextSummary,
      },
      { status: 200, headers: { "cache-control": "no-store" } }
    );
  } catch (err) {
    const msg = err instanceof Error ? `${err.name}: ${err.message}` : String(err);
    console.error(`[discuss] Unhandled error: ${msg}`);
    return Response.json(
      { ok: false, message: "AI考察処理中に予期しないエラーが発生しました。", detail: msg.slice(0, 220) },
      { status: 500, headers: { "cache-control": "no-store" } }
    );
  }
}

export async function onRequest(): Promise<Response> {
  return Response.json(
    { ok: false, message: "Method Not Allowed" },
    { status: 405, headers: { "cache-control": "no-store" } }
  );
}
