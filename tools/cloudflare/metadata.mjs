// SPDX-License-Identifier: AGPL-3.0-or-later
const tmdb = "https://api.themoviedb.org/3";
const noStore = { "Cache-Control": "no-store" };

function imdbId(value) {
  return typeof value === "string" && /^tt\d{5,10}$/.test(value) ? value : undefined;
}

function imagePath(value) {
  return typeof value === "string" && /^\/[\w.-]{1,80}\.(?:jpg|png)$/.test(value) ? value : undefined;
}

// TMDB lists other names under titles for films and under results for shows.
function alternativeTitles(value) {
  const names = (value?.titles ?? value?.results)?.map(({ title }) => title)
    .filter(title => typeof title === "string" && title.length <= 200);
  return names && [...new Set(names)].slice(0, 60);
}

function movieFields(item) {
  return {
    id: item.id, title: item.title, name: item.name,
    release_date: item.release_date, first_air_date: item.first_air_date,
    poster_path: item.poster_path,
    imdb_id: imdbId(item.imdb_id ?? item.external_ids?.imdb_id),
    genres: item.genres?.map(({ name }) => ({ name })),
    // Used to rank search results.
    original_title: item.original_title ?? item.original_name,
    original_language: item.original_language, origin_country: item.origin_country,
    popularity: item.popularity, vote_count: item.vote_count, vote_average: item.vote_average, genre_ids: item.genre_ids,
    runtime: item.runtime, episode_run_time: item.episode_run_time,
    number_of_episodes: item.number_of_episodes, number_of_seasons: item.number_of_seasons,
    alternative_titles: alternativeTitles(item.alternative_titles),
  };
}

// Details rarely change, so one TMDB answer serves every viewer for a day. Searches stay live.
const detailSeconds = 86400;

export async function metadata(request, url, env, ctx) {
  if (request.method !== "GET") return new Response(null, { status: 405, headers: noStore });
  const token = env.TMDB_READ_TOKEN;
  const path = url.pathname.slice("/metadata".length);
  if (path === "/health" && !url.search) {
    return Response.json({ configured: Boolean(token) }, { headers: noStore });
  }
  const search = path.match(/^\/search\/(movie|tv)$/);
  const details = /^\/(movie|tv)\/[1-9]\d{0,9}$/.test(path)
    || /^\/tv\/[1-9]\d{0,9}\/season\/\d{1,2}\/episode\/[1-9]\d{0,2}$/.test(path);
  if (!search && !details) return new Response(null, { status: 404, headers: noStore });
  if (url.search.length > 1200 || (details && url.search)) {
    return new Response(null, { status: 400, headers: noStore });
  }
  const target = new URL(tmdb + path);
  if (search) {
    const yearKey = search[1] === "movie" ? "year" : "first_air_date_year";
    const query = url.searchParams.get("query")?.trim() ?? "";
    const year = url.searchParams.get(yearKey);
    // Titles can contain ":", "/", "&", "#" and "?"; refuse only links, file paths and control characters.
    if (!query || query.length > 180 || /[\\\x00-\x1f\x7f]|:\/\/|^(?:[A-Za-z]:[\\/]|\/)/u.test(query)
        || (year !== null && !/^(18|19|20)\d{2}$/.test(year))
        || Array.from(url.searchParams.keys()).some(key => key !== "query" && key !== yearKey)
        || url.searchParams.getAll("query").length !== 1
        || url.searchParams.getAll(yearKey).length > 1) {
      return new Response(null, { status: 400, headers: noStore });
    }
    target.searchParams.set("query", query);
    if (year) target.searchParams.set(yearKey, year);
  } else if (!path.includes("/episode/")) {
    // One request returns the IMDb ID for card buttons. TV details have it only under external_ids.
    target.searchParams.set("append_to_response", "external_ids,alternative_titles");
  }
  // The plugin names these states in Diagnostics: missing setup, throttling and outages differ.
  if (!token) return new Response(null, { status: 503, headers: { ...noStore, "X-Relay-Reason": "not-configured" } });

  const cache = !search && typeof caches !== "undefined" ? caches.default : null;
  const key = cache && new Request(target.href);
  try {
    const hit = cache && await cache.match(key);
    if (hit) return new Response(hit.body, { headers: { ...noStore, "Content-Type": "application/json", "X-Relay-Cache": "hit" } });
  } catch {
    // A cache outage only means asking TMDB.
  }
  try {
    const client = request.headers.get("CF-Connecting-IP") || "unknown";
    if (!(await env.TMDB_LIMIT.limit({ key: client })).success) {
      return new Response(null, { status: 429, headers: { ...noStore, "Retry-After": "60" } });
    }
    const result = await fetch(target, {
      headers: {
        Authorization: "Bearer " + token,
        Accept: "application/json",
        "User-Agent": "mpv-rich-presence/1.0 (https://github.com/Sirye8/mpv-rich-presence)",
      },
      redirect: "manual",
      signal: AbortSignal.timeout(6000),
    });
    if (result.ok && result.headers.get("Content-Type")?.includes("application/json")) {
      const data = await result.json();
      const output = search ? { results: data.results.slice(0, 10).map(movieFields) }
        : path.includes("/episode/") ? { name: data.name, still_path: imagePath(data.still_path), runtime: data.runtime }
        : movieFields(data);
      if (cache) {
        const stored = cache.put(key, Response.json(output, { headers: { "Cache-Control": `public, max-age=${detailSeconds}` } }))
          .catch(() => {});
        if (ctx?.waitUntil) ctx.waitUntil(stored); else await stored;
      }
      return Response.json(output, { headers: noStore });
    }
    if (result.status === 404) return new Response(null, { status: 404, headers: noStore });
  } catch {
    // Keep the fallback available even if the service or limiter is down.
  }
  return new Response(null, { status: 502, headers: noStore });
}
