interface AuthEnv {
  DASHBOARD_PASSCODE?: string;
  AUTH_SIGNING_SECRET?: string;
}

interface PagesContext {
  request: Request;
  env: AuthEnv;
  next: () => Promise<Response>;
}

const COOKIE_NAME = "mk_auth";
const COOKIE_TTL_SEC = 60 * 60 * 24 * 30; // 30 days

function toHex(buf: ArrayBuffer): string {
  return Array.from(new Uint8Array(buf))
    .map((b) => b.toString(16).padStart(2, "0"))
    .join("");
}

function timingSafeEqual(a: string, b: string): boolean {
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

function getCookie(request: Request, name: string): string | undefined {
  const raw = request.headers.get("cookie") || "";
  if (!raw) return undefined;
  const parts = raw.split(";");
  for (const part of parts) {
    const idx = part.indexOf("=");
    if (idx < 0) continue;
    const k = part.slice(0, idx).trim();
    if (k === name) {
      return decodeURIComponent(part.slice(idx + 1).trim());
    }
  }
  return undefined;
}

function buildCookieHeader(value: string, maxAge: number): string {
  return `${COOKIE_NAME}=${encodeURIComponent(value)}; Path=/; Max-Age=${maxAge}; HttpOnly; Secure; SameSite=Lax`;
}

async function signPayload(payload: string, secret: string): Promise<string> {
  const enc = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    enc.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const sig = await crypto.subtle.sign("HMAC", key, enc.encode(payload));
  return toHex(sig);
}

async function createToken(secret: string): Promise<string> {
  const exp = Math.floor(Date.now() / 1000) + COOKIE_TTL_SEC;
  const payload = `mk1.${exp}`;
  const sig = await signPayload(payload, secret);
  return `${payload}.${sig}`;
}

async function verifyToken(token: string | undefined, secret: string): Promise<boolean> {
  if (!token) return false;
  const parts = token.split(".");
  if (parts.length !== 3 || parts[0] !== "mk1") return false;
  const exp = Number(parts[1]);
  if (!Number.isFinite(exp) || exp < Math.floor(Date.now() / 1000)) return false;
  const expected = await signPayload(`mk1.${parts[1]}`, secret);
  return timingSafeEqual(parts[2], expected);
}

function loginHtml(errorMsg = ""): string {
  const errBlock = errorMsg ? `<div class="err">${errorMsg}</div>` : "";
  return `<!DOCTYPE html>
<html lang="ja">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, viewport-fit=cover">
<meta name="robots" content="noindex, nofollow">
<meta name="theme-color" content="#090e1a">
<meta name="apple-mobile-web-app-capable" content="yes">
<meta name="apple-mobile-web-app-title" content="マルハンけやき台予想">
<title>ログイン | マルハン水戸けやき台店 狙い台ダッシュボード</title>
<style>
  * { box-sizing: border-box; margin: 0; padding: 0; }
  body {
    font-family: -apple-system, BlinkMacSystemFont, "Hiragino Sans", sans-serif;
    background: radial-gradient(circle at top right, #172554 0%, #090e1a 55%);
    color: #f8fafc;
    min-height: 100dvh;
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 20px;
  }
  .card {
    width: 100%;
    max-width: 380px;
    background: rgba(17, 24, 39, 0.92);
    border: 1px solid rgba(148, 163, 184, 0.22);
    border-radius: 18px;
    padding: 28px 22px;
    box-shadow: 0 20px 50px rgba(0,0,0,0.45);
  }
  .badge {
    display: inline-block;
    font-size: 0.72rem;
    font-weight: 700;
    padding: 4px 10px;
    border-radius: 999px;
    background: rgba(245, 158, 11, 0.18);
    color: #fbbf24;
    border: 1px solid rgba(245, 158, 11, 0.4);
    margin-bottom: 12px;
  }
  h1 { font-size: 1.25rem; font-weight: 800; margin-bottom: 8px; }
  p { font-size: 0.82rem; color: #94a3b8; margin-bottom: 18px; line-height: 1.5; }
  label { display: block; font-size: 0.78rem; color: #cbd5e1; margin-bottom: 6px; font-weight: 600; }
  input[type="password"] {
    width: 100%;
    padding: 13px 14px;
    border-radius: 11px;
    border: 1px solid rgba(148, 163, 184, 0.3);
    background: #0f172a;
    color: #f8fafc;
    font-size: 1rem;
    outline: none;
    margin-bottom: 14px;
  }
  input[type="password"]:focus { border-color: #38bdf8; box-shadow: 0 0 0 3px rgba(56,189,248,0.2); }
  button {
    width: 100%;
    padding: 13px;
    border: none;
    border-radius: 11px;
    background: linear-gradient(135deg, #0284c7, #2563eb);
    color: #fff;
    font-size: 0.95rem;
    font-weight: 800;
    cursor: pointer;
    touch-action: manipulation;
  }
  button:active { transform: scale(0.98); opacity: 0.92; }
  .err {
    background: rgba(244, 63, 94, 0.16);
    border: 1px solid rgba(244, 63, 94, 0.45);
    color: #fda4af;
    padding: 9px 12px;
    border-radius: 9px;
    font-size: 0.82rem;
    margin-bottom: 14px;
  }
  .hint { font-size: 0.72rem; color: #64748b; text-align: center; margin-top: 14px; }
</style>
</head>
<body>
  <div class="card">
    <div class="badge">🔒 プライベート保護</div>
    <h1>🌺 マルハン水戸けやき台店 ダッシュボード</h1>
    <p>パスコードを入力してください。認証後はこのスマホで30日間ログイン状態が維持されます。</p>
    ${errBlock}
    <form method="POST" action="/_auth/login">
      <label for="passcode">パスコード</label>
      <input id="passcode" name="passcode" type="password" autocomplete="current-password" placeholder="パスコードを入力" required autofocus>
      <button type="submit">ロック解除して開く</button>
    </form>
    <div class="hint">※ サーバー側認証で保護されています</div>
  </div>
</body>
</html>`;
}

export async function onRequest(context: PagesContext): Promise<Response> {
  const { request, env, next } = context;
  const url = new URL(request.url);

  // LINE Messaging API webhook authenticates via HMAC-SHA256 x-line-signature inside api/line-webhook.ts
  // Bypass dashboard passcode middleware early so LINE webhooks are never blocked or delayed here
  if (url.pathname === "/api/line-webhook" || url.pathname === "/api/line-webhook/") {
    try {
      return await next();
    } catch (err) {
      const msg = err instanceof Error ? `${err.name}: ${err.message}` : String(err);
      console.error(`[middleware] /api/line-webhook unhandled error: ${msg}`);
      return Response.json(
        { ok: false, middleware_error: msg },
        { status: 200, headers: { "cache-control": "no-store" } }
      );
    }
  }

  const expectedPass = env.DASHBOARD_PASSCODE;
  const signingSecret = env.AUTH_SIGNING_SECRET || expectedPass || "";

  // Fail closed if passcode is not configured
  if (!expectedPass || !signingSecret) {
    return new Response("Auth configuration missing.", {
      status: 503,
      headers: { "content-type": "text/plain; charset=utf-8", "cache-control": "no-store" },
    });
  }

  if (url.pathname === "/_auth/logout") {
    return new Response(null, {
      status: 302,
      headers: {
        location: new URL("/", request.url).toString(),
        "set-cookie": buildCookieHeader("", 0),
        "cache-control": "no-store",
      },
    });
  }

  if (url.pathname === "/_auth/login" && request.method === "POST") {
    let submitted = "";
    const ct = request.headers.get("content-type") || "";
    if (ct.includes("application/json")) {
      const body = (await request.json().catch(() => ({}))) as { passcode?: unknown };
      submitted = String(body?.passcode ?? "");
    } else {
      const form = await request.formData().catch(() => null);
      submitted = String(form?.get("passcode") ?? "");
    }

    if (timingSafeEqual(submitted.trim(), expectedPass)) {
      const token = await createToken(signingSecret);
      return new Response(null, {
        status: 302,
        headers: {
          location: new URL("/", request.url).toString(),
          "set-cookie": buildCookieHeader(token, COOKIE_TTL_SEC),
          "cache-control": "no-store",
        },
      });
    }

    return new Response(loginHtml("パスコードが正しくありません。もう一度入力してください。"), {
      status: 401,
      headers: {
        "content-type": "text/html; charset=utf-8",
        "cache-control": "no-store",
        "x-robots-tag": "noindex, nofollow",
      },
    });
  }

  const token = getCookie(request, COOKIE_NAME);
  const ok = await verifyToken(token, signingSecret);

  if (ok) {
    return next();
  }

  if (url.pathname.startsWith("/api/") || url.pathname.startsWith("/data/")) {
    return Response.json(
      { ok: false, error: "unauthorized", message: "ログインの有効期限が切れました。ページを再読み込みして再ログインしてください。" },
      { status: 401, headers: { "cache-control": "no-store" } }
    );
  }

  return new Response(loginHtml(), {
    status: 200,
    headers: {
      "content-type": "text/html; charset=utf-8",
      "cache-control": "no-store",
      "x-robots-tag": "noindex, nofollow",
    },
  });
}
