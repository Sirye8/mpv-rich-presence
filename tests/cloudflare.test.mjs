// SPDX-License-Identifier: AGPL-3.0-or-later
import test from "node:test";
import assert from "node:assert/strict";
import worker from "../tools/login/exchange.mjs";
import relay from "../tools/cloudflare/worker.mjs";

test("TMDB relay accepts only public metadata requests and keeps the credential server-side", async t => {
  const root = "https://login.example.org";
  const request = path => new Request(root + path, { headers: { Cookie: "private", Authorization: "private" } });
  const env = { TMDB_READ_TOKEN: "test-token", TMDB_LIMIT: { limit: async () => ({ success: true }) } };
  assert.deepEqual(await (await relay.fetch(request("/metadata/health"))).json(), { configured: false });
  assert.equal((await relay.fetch(request("/metadata/search/movie?query=Interstellar"))).status, 503);
  const upstream = t.mock.method(globalThis, "fetch", async (target, options) => {
    assert.equal(target.href, "https://api.themoviedb.org/3/search/movie?query=Interstellar&year=2014");
    assert.equal(options.headers.Authorization, "Bearer test-token");
    assert.equal(options.headers.Cookie, undefined);
    assert.equal(options.redirect, "manual");
    return Response.json({ results: [{ id: 157336, title: "Interstellar", overview: "Unused data" }] });
  });
  for (const path of ["/metadata/account", "/metadata/search/movie?query=%2Fprivate%2Fpath",
    "/metadata/search/movie?query=Interstellar&append_to_response=account",
    "/metadata/search/movie?query=One&query=Two", "/metadata/movie/12?api_key=bad"]) {
    assert.ok((await relay.fetch(request(path), env)).status >= 400);
  }
  assert.equal(upstream.mock.callCount(), 0);
  const response = await relay.fetch(request("/metadata/search/movie?query=Interstellar&year=2014"), env);
  assert.deepEqual(await response.json(), { results: [{ id: 157336, title: "Interstellar" }] });
  assert.equal(response.headers.get("Cache-Control"), "no-store");
  env.TMDB_LIMIT.limit = async () => ({ success: false });
  assert.equal((await relay.fetch(request("/metadata/search/movie?query=Interstellar"), env)).status, 429);
  assert.equal(upstream.mock.callCount(), 1);
});

test("TMDB relay searches titles with punctuation but still refuses links and paths", async t => {
  const root = "https://login.example.org";
  const env = { TMDB_READ_TOKEN: "test-token", TMDB_LIMIT: { limit: async () => ({ success: true }) } };
  const searched = [];
  t.mock.method(globalThis, "fetch", async target => {
    searched.push(target.searchParams.get("query"));
    return Response.json({ results: [] });
  });
  const titles = ["Re:Zero", "Fate/Zero", "Mission: Impossible", "Marley & Me", "#Alive", "What's Up, Doc?"];
  for (const title of titles) {
    const response = await relay.fetch(new Request(root + "/metadata/search/movie?query=" + encodeURIComponent(title)), env);
    assert.equal(response.status, 200, title);
  }
  assert.deepEqual(searched, titles);
  for (const query of ["https://example.com/x", "C:\\Videos\\a.mkv", "C:/Videos/a.mkv", "/private/path", "a\u0000b"]) {
    const response = await relay.fetch(new Request(root + "/metadata/search/movie?query=" + encodeURIComponent(query)), env);
    assert.equal(response.status, 400, query);
  }
  assert.equal(searched.length, titles.length);
});

test("the relay names missing setup and outages, and counts routes without titles", async t => {
  const root = "https://login.example.org";
  const points = [];
  const env = { TMDB_READ_TOKEN: "", TMDB_LIMIT: { limit: async () => ({ success: true }) },
    REQUESTS: { writeDataPoint: point => points.push(point) } };
  const missing = await relay.fetch(new Request(root + "/metadata/search/movie?query=Secret%20Title"), env);
  assert.equal(missing.status, 503);
  assert.equal(missing.headers.get("X-Relay-Reason"), "not-configured");
  env.TMDB_READ_TOKEN = "test-token";
  t.mock.method(globalThis, "fetch", async () => { throw new Error("upstream down"); });
  const outage = await relay.fetch(new Request(root + "/metadata/tv/84958/season/2/episode/4"), env);
  assert.equal(outage.status, 502);
  assert.equal(outage.headers.get("X-Relay-Reason"), null);
  await relay.fetch(new Request(root + "/metadata/movie/157336"), env);
  assert.deepEqual(points.map(point => point.blobs), [
    ["/metadata/search", "503"], ["/metadata/episode", "502"], ["/metadata/details", "502"]]);
  assert.ok(!JSON.stringify(points).includes("Secret"), "A title reached the counters");
  await relay.fetch(new Request(root + "/metadata/search/movie?query=x"), { ...env, REQUESTS: { writeDataPoint() { throw Error(); } } });
});

test("TMDB details include a validated IMDb ID in the same request", async t => {
  const env = { TMDB_READ_TOKEN: "test-token", TMDB_LIMIT: { limit: async () => ({ success: true }) } };
  const seen = [];
  t.mock.method(globalThis, "fetch", async target => {
    seen.push(target.href);
    if (target.pathname.endsWith("/movie/157336"))
      return Response.json({ id: 157336, title: "Interstellar", imdb_id: "tt0816692", budget: 1, runtime: 169,
        alternative_titles: { titles: [{ title: "Flora's Letter", type: "" }] } });
    if (target.pathname.endsWith("/tv/93405"))
      return Response.json({ id: 93405, name: "Squid Game", external_ids: { imdb_id: "tt10919420", facebook_id: "x" },
        alternative_titles: { results: [{ iso_3166_1: "KR", title: "Ojingeo Game" }, { title: "Ojingeo Game" }, { title: 5 }] } });
    if (target.pathname.endsWith("/tv/1"))
      return Response.json({ id: 1, name: "Bad", external_ids: { imdb_id: "javascript:alert(1)" } });
    return Response.json({ name: "Episode", runtime: 63, overview: "x" });
  });
  const get = async path => (await relay.fetch(new Request("https://login.example.org/metadata" + path), env)).json();
  assert.deepEqual(await get("/movie/157336"), { id: 157336, title: "Interstellar", imdb_id: "tt0816692", runtime: 169,
    alternative_titles: ["Flora's Letter"] });
  assert.deepEqual(await get("/tv/93405"), { id: 93405, name: "Squid Game", imdb_id: "tt10919420",
    alternative_titles: ["Ojingeo Game"] });
  assert.equal((await get("/tv/1")).imdb_id, undefined);
  assert.deepEqual(await get("/tv/93405/season/1/episode/2"), { name: "Episode", runtime: 63 });
  assert.deepEqual(seen, [
    "https://api.themoviedb.org/3/movie/157336?append_to_response=external_ids%2Calternative_titles",
    "https://api.themoviedb.org/3/tv/93405?append_to_response=external_ids%2Calternative_titles",
    "https://api.themoviedb.org/3/tv/1?append_to_response=external_ids%2Calternative_titles",
    "https://api.themoviedb.org/3/tv/93405/season/1/episode/2",
  ]);
});

test("a viewer exchanges one code with the original verifier", async t => {
  const origin = "https://login.example.org";
  const env = { ANILIST_CLIENT_ID: "55822", ANILIST_CLIENT_SECRET: "test-only" };
  const verifier = "v".repeat(64);
  const state = "s".repeat(32);
  const challenge = Buffer.from(await crypto.subtle.digest("SHA-256", new TextEncoder().encode(verifier))).toString("base64url");
  function post(path, fields) {
    const body = JSON.stringify(fields);
    return worker.fetch(new Request(origin + path, { method: "POST", body, headers: { "Content-Length": String(Buffer.byteLength(body)) } }), env);
  }
  const start = await (await post("/start", { challenge, state })).json();
  const params = new URL(start.authorize).searchParams;
  assert.equal(params.get("code_challenge"), challenge);
  assert.equal(params.get("redirect_uri"), origin + "/callback");
  const callback = origin + "/callback?code=example-code&state=" + params.get("state");
  const declined = await worker.fetch(new Request(origin + "/callback?error=access_denied&state=" + params.get("state")), env);
  assert.equal(declined.status, 303);
  const declineLocation = new URL(declined.headers.get("Location"));
  assert.equal(declineLocation.searchParams.get("state"), state);
  assert.equal(declineLocation.searchParams.get("error"), "access_denied");
  const response = await worker.fetch(new Request(callback), env);
  assert.equal(response.status,303);
  const location = new URL(response.headers.get("Location"));
  assert.equal(location.origin, "http://127.0.0.1:47653");
  assert.equal(location.searchParams.get("state"),state);
  assert.ok(!location.href.includes("example-code"));
  const ticket = location.searchParams.get("code");
  let used=false;
  const provider=t.mock.method(globalThis,"fetch",async (url, req) => {
    assert.equal(url,"https://anilist.co/api/v2/oauth/token");
    assert.equal(req.redirect,"manual");
    const body = JSON.parse(req.body);
    assert.equal(body.code_verifier,verifier);
    assert.equal(body.client_secret,env.ANILIST_CLIENT_SECRET);
    assert.equal(body.code,"example-code");
    if (used) return Response.json({}, {status:400});
    used=true;
    return Response.json({access_token:"viewer-token"});
  });
  assert.equal((await post("/redeem",{ticket,verifier:"x".repeat(64)})).status,400);
  assert.equal(provider.mock.callCount(),0);
  assert.deepEqual(await (await post("/redeem",{ticket,verifier})).json(), {access_token:"viewer-token"});
  assert.equal((await post("/redeem",{ticket,verifier})).status,400);
  t.mock.method(Date,"now",()=>new Date().getTime()+300000);
  assert.equal((await worker.fetch(new Request(callback),env)).status,400);
  assert.equal((await post("/redeem",{ticket,verifier})).status,400);
  assert.equal(provider.mock.callCount(),2);
});

test("the relay forwards only sign-in routes without following the callback", async t => {
  const origin = "https://mpv-anilist-login.si-based.workers.dev";
  const provider = t.mock.method(globalThis, "fetch", async (url, req) => {
    assert.equal(url.origin, "https://mpv-anilist-login.netlify.app");
    assert.equal(req.redirect, "manual");
    assert.equal(req.headers.has("Cookie"), false);
    assert.equal(req.headers.has("Authorization"), false);
    if (url.pathname === "/callback") {
      assert.equal(url.searchParams.get("state"), "opaque-state");
      return new Response(null, { status: 303, headers: {
        Location: "http://127.0.0.1:47653/callback?code=encrypted-ticket",
        "Cache-Control": "no-store",
      } });
    }
    assert.equal(url.pathname, "/start");
    assert.equal(await new Response(req.body).text(), "{}");
    assert.equal(req.headers.get("Content-Length"), "2");
    return Response.json({ authorize: "https://anilist.co/api/v2/oauth/authorize" });
  });
  for (const path of ["/", "/probe", "/https://example.org", "//example.org"]) {
    assert.equal((await relay.fetch(new Request(origin + path))).status, 404);
  }
  assert.equal((await relay.fetch(new Request(origin + "/redeem"))).status, 404);
  const start = await relay.fetch(new Request(origin + "/start", {
    method: "POST", body: "{}", headers: { "Content-Length": "2", Cookie: "private", Authorization: "private" },
  }));
  assert.equal(start.status, 200);
  const callback = await relay.fetch(new Request(origin + "/callback?state=opaque-state"));
  assert.equal(callback.status, 303);
  assert.equal(new URL(callback.headers.get("Location")).hostname, "127.0.0.1");
  assert.equal(callback.headers.get("Cache-Control"), "no-store");
  assert.equal(provider.mock.callCount(), 2);
  provider.mock.mockImplementation(() => { throw Error("network failure"); });
  assert.equal((await relay.fetch(new Request(origin + "/health"))).status, 503);
});

test("sign-in steps are rate limited per address, but health checks are not", async t => {
  const origin = "https://mpv-anilist-login.si-based.workers.dev";
  const keys = [];
  let allowed = true;
  const env = { LOGIN_LIMIT: { limit: async ({ key }) => { keys.push(key); return { success: allowed }; } } };
  const provider = t.mock.method(globalThis, "fetch", async () => Response.json({ ok: true }));
  const send = (path, ip = "203.0.113.7") => relay.fetch(new Request(origin + path, {
    method: path === "/start" || path === "/redeem" ? "POST" : "GET", body: path === "/start" || path === "/redeem" ? "{}" : undefined,
    headers: { "CF-Connecting-IP": ip, "Content-Length": "2" },
  }), env);
  for (const path of ["/start", "/callback?state=x", "/redeem"]) assert.equal((await send(path)).status, 200);
  assert.deepEqual(keys, ["203.0.113.7", "203.0.113.7", "203.0.113.7"]);
  allowed = false;
  const limited = await send("/redeem");
  assert.equal(limited.status, 429);
  assert.equal(limited.headers.get("Retry-After"), "60");
  assert.match((await limited.json()).error, /Wait a minute/);
  assert.equal((await send("/health")).status, 200);
  assert.equal(keys.length, 4);
  assert.equal(provider.mock.callCount(), 4);
});

test("the exchange uses its public relay origin for authorization and health", async () => {
  const env = { ANILIST_CLIENT_ID: "55822", ANILIST_CLIENT_SECRET: "test-only",
    ANILIST_PUBLIC_ORIGIN: "https://relay.example.org" };
  const origin = "https://exchange.example.org";
  const health = await (await worker.fetch(new Request(origin + "/health"), env)).json();
  assert.equal(health.redirect_uri, env.ANILIST_PUBLIC_ORIGIN + "/callback");
  const body = JSON.stringify({ state: "s".repeat(32), challenge: "c".repeat(43) });
  const result = await (await worker.fetch(new Request(origin + "/start", {
    method: "POST", body, headers: { "Content-Length": String(body.length) },
  }), env)).json();
  assert.equal(new URL(result.authorize).searchParams.get("redirect_uri"), health.redirect_uri);
  assert.equal(JSON.stringify(result).includes(env.ANILIST_CLIENT_SECRET), false);
});

test("TMDB relay keeps details for a day and never caches searches", async t => {
  const root = "https://login.example.org";
  const stored = new Map();
  globalThis.caches = { default: {
    match: async key => stored.get(key.url)?.clone(),
    put: async (key, response) => { stored.set(key.url, response); },
  } };
  t.after(() => { delete globalThis.caches; });
  let limited = 0;
  const env = { TMDB_READ_TOKEN: "test-token", TMDB_LIMIT: { limit: async () => { limited++; return { success: true }; } } };
  const upstream = t.mock.method(globalThis, "fetch", async target => Response.json(
    target.pathname.includes("/search/") ? { results: [] } : { id: 157336, title: "Interstellar", external_ids: { imdb_id: "tt0816692" } }));
  for (let i = 0; i < 2; i++) {
    const response = await relay.fetch(new Request(root + "/metadata/movie/157336"), env);
    assert.equal((await response.json()).imdb_id, "tt0816692");
    assert.equal(response.headers.get("Cache-Control"), "no-store");
    assert.equal(response.headers.get("X-Relay-Cache"), i ? "hit" : null);
  }
  assert.match(stored.get("https://api.themoviedb.org/3/movie/157336?append_to_response=external_ids%2Calternative_titles").headers.get("Cache-Control"), /max-age=86400/);
  for (let i = 0; i < 2; i++) await relay.fetch(new Request(root + "/metadata/search/movie?query=Interstellar"), env);
  assert.equal(upstream.mock.callCount(), 3);
  // A cached answer does not use up the caller's per-minute allowance.
  assert.equal(limited, 3);
  assert.equal(stored.size, 1);
});

