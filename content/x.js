// X / Twitter: media comes from GraphQL responses the page already loaded (captured by
// inject/hook.js); falls back to the public syndication endpoint for anything not seen yet.
(() => {
  const MG = globalThis.MG;
  if (!MG || MG.site) return;
  MG.site = 'x';

  const cache = new Map(); // tweet id -> { id, author, media, quotedId, text }
  const idFromUrl = (u) => (String(u || '').match(/\/status(?:es)?\/(\d+)/) || [])[1] || null;

  function remember(id, author, media, quotedId, text) {
    const p = cache.get(id) || { id, media: [] };
    cache.set(id, {
      id,
      author: author || p.author,
      media: media?.length ? media : p.media,
      quotedId: quotedId || p.quotedId,
      text: text || p.text,
    });
  }

  // A tweet's media wherever this response keeps it: legacy.extended_entities as before, else any
  // media object (photo / video / GIF with a media key) in the tweet itself, not in a quoted tweet,
  // a retweet or a card. Age-restricted posts don't always carry extended_entities.
  const SKIP = new Set(['quoted_status_result', 'retweeted_status_result', 'quotedRefResult', 'card', 'core', 'user_results']);
  function mediaIn(tweet) {
    const direct = tweet.legacy?.extended_entities?.media;
    if (direct?.length) return direct;
    const found = [], seen = new Set();
    const visit = (o, depth) => {
      if (!o || typeof o !== 'object' || depth > 12) return;
      if (Array.isArray(o)) { for (const x of o) visit(x, depth + 1); return; }
      if ((o.media_key || o.id_str) && ['photo', 'video', 'animated_gif'].includes(o.type) && (o.media_url_https || o.video_info)) {
        const k = o.media_key || o.id_str;
        if (!seen.has(k) || (o.video_info && !found.find((m) => (m.media_key || m.id_str) === k)?.video_info)) {
          const at = found.findIndex((m) => (m.media_key || m.id_str) === k);
          if (at >= 0) found[at] = o; else found.push(o);
          seen.add(k);
        }
        return;
      }
      for (const key in o) if (!SKIP.has(key)) visit(o[key], depth + 1);
    };
    visit(tweet, 0);
    return found;
  }

  MG.onJson = (json) => MG.walk(json, (o) => {
    if (typeof o.rest_id === 'string' && o.legacy && typeof o.legacy === 'object' &&
        ('full_text' in o.legacy || o.legacy.extended_entities || o.legacy.entities)) {
      const u = o.core?.user_results?.result;
      remember(o.rest_id, u?.legacy?.screen_name || u?.core?.screen_name,
        mediaIn(o), o.legacy.quoted_status_id_str, o.note_tweet?.note_tweet_results?.result?.text || o.legacy.full_text);
    } else if (typeof o.id_str === 'string' && o.extended_entities?.media) {
      remember(o.id_str, o.user?.screen_name, o.extended_entities.media, o.quoted_status_id_str, o.full_text || o.text);
    }
  });

  // ---- Logged-in fallback: X's own GraphQL API (the call the page makes for a single post),
  // with your session (cookies + the csrf token). Its query id changes with X's releases, so it
  // is read from X's own scripts; features X adds later are filled in from its error message.
  const BEARER = 'AAAAAAAAAAAAAAAAAAAAANRILgAAAAAAnNwIzUejRCOuH5E6I8xnZz4puTs%3D1Zv7ttfk8LF81IUq16cHjhLTvJu4FA33AGWWjCpTnA';
  let queryId = null;
  const features = {
    creator_subscriptions_tweet_preview_api_enabled: true, premium_content_api_read_enabled: false, communities_web_enable_tweet_community_results_fetch: true,
    c9s_tweet_anatomy_moderator_badge_enabled: true, responsive_web_grok_analyze_button_fetch_trends_enabled: false, responsive_web_grok_analyze_post_followups_enabled: false,
    responsive_web_jetfuel_frame: false, responsive_web_grok_share_attachment_enabled: true, articles_preview_enabled: true, responsive_web_edit_tweet_api_enabled: true,
    graphql_is_translatable_rweb_tweet_is_translatable_enabled: true, view_counts_everywhere_api_enabled: true, longform_notetweets_consumption_enabled: true,
    responsive_web_twitter_article_tweet_consumption_enabled: true, tweet_awards_web_tipping_enabled: false, responsive_web_grok_show_grok_translated_post: false,
    responsive_web_grok_analysis_button_from_backend: false, creator_subscriptions_quote_tweet_preview_enabled: false, freedom_of_speech_not_reach_fetch_enabled: true,
    standardized_nudges_misinfo: true, tweet_with_visibility_results_prefer_gql_limited_actions_policy_enabled: true, longform_notetweets_rich_text_read_enabled: true,
    longform_notetweets_inline_media_enabled: true, payments_enabled: false, profile_label_improvements_pcf_label_in_post_enabled: true, rweb_tipjar_consumption_enabled: true,
    verified_phone_label_enabled: false, responsive_web_grok_image_annotation_enabled: true, responsive_web_graphql_skip_user_profile_image_extensions_enabled: false,
    responsive_web_graphql_timeline_navigation_enabled: true, responsive_web_enhance_cards_enabled: false,
  };
  async function findQueryId() {
    if (queryId) return queryId;
    // X's scripts (main first), read through the service worker (no CORS there).
    const all = [...new Set([
      ...[...document.scripts].map((s) => s.src),
      ...performance.getEntriesByType('resource').map((e) => e.name),
    ].filter((u) => /^https:\/\/[\w.-]*(twimg\.com|x\.com)\/responsive-web\/.+\.js(\?|$)/.test(u)))];
    const scripts = [...all.filter((u) => /\/main\.[^/]*\.js/.test(u)), ...all.filter((u) => !/\/main\.[^/]*\.js/.test(u))].slice(0, 40);
    if (!scripts.length) throw new Error("couldn't list X's scripts");
    for (const u of scripts) {
      try {
        const js = await MG.bgFetchText(u);
        const m = js.match(/queryId:\s*"([\w-]+)",\s*operationName:\s*"TweetResultByRestId"/);
        if (m) return (queryId = m[1]);
      } catch {}
    }
    return null;
  }
  async function graphql(id) {
    const qid = await findQueryId();
    if (!qid) throw new Error("couldn't find X's API version in its scripts");
    const csrf = (document.cookie.match(/(?:^|;\s*)ct0=([^;]+)/) || [])[1];
    if (!csrf) throw new Error('not logged in (no session cookie)');
    const variables = { tweetId: id, withCommunity: false, includePromotedContent: false, withVoice: false };
    for (let attempt = 0; attempt < 3; attempt++) {
      const url = `${location.origin}/i/api/graphql/${qid}/TweetResultByRestId?variables=${encodeURIComponent(JSON.stringify(variables))}` +
        `&features=${encodeURIComponent(JSON.stringify(features))}&fieldToggles=${encodeURIComponent(JSON.stringify({ withArticleRichContentState: false, withArticlePlainText: false }))}`;
      const r = await fetch(url, { credentials: 'include', headers: { authorization: `Bearer ${decodeURIComponent(BEARER)}`, 'x-csrf-token': csrf, 'x-twitter-active-user': 'yes', 'x-twitter-auth-type': 'OAuth2Session' } });
      const j = await r.json().catch(() => null);
      // "The following features cannot be null: a, b": add them and ask again.
      const missing = (j?.errors || []).map((e) => String(e.message || '').match(/cannot be null:\s*(.+)$/)?.[1]).filter(Boolean).join(',');
      if (missing) { for (const f of missing.split(/\s*,\s*/)) if (f) features[f.trim()] = true; continue; }
      if (!r.ok) throw new Error(`X API HTTP ${r.status}`);
      MG.onJson(j);
      const t = cache.get(id);
      if (t?.media.length) return t;
      const why = j?.data?.tweetResult?.result?.__typename || j?.data?.tweetResult?.result?.reason || (j?.errors?.[0]?.message ?? 'no media in the answer');
      throw new Error(`X API: ${why}`);
    }
    throw new Error('X API kept asking for new features');
  }

  function twimg(u, name) {
    const url = new URL(u);
    const ext = (url.pathname.match(/\.(\w+)$/) || [])[1] || 'jpg';
    return { url: `${url.origin}${url.pathname.replace(/\.\w+$/, '')}?format=${ext}&name=${name}`, ext };
  }

  function itemsFor(t) {
    const media = t.media || [];
    return media.map((m, i) => {
      const base = { site: 'x', postId: t.id, author: t.author, desc: t.text, index: i, count: media.length, postUrl: `https://x.com/${t.author || 'i'}/status/${t.id}` };
      const thumb = m.media_url_https ? twimg(m.media_url_https, 'small').url : '';
      if (m.type === 'photo') {
        const { url, ext } = twimg(m.media_url_https, 'orig');
        const oi = m.original_info;
        return MG.item({ ...base, kind: 'image', thumb, label: oi ? `${oi.width}×${oi.height}` : '', source: { type: 'url', urls: [url, m.media_url_https], ext } });
      }
      const all = m.video_info?.variants || [];
      const vs = all
        .filter((v) => v.content_type === 'video/mp4' && v.url)
        .sort((a, b) => (b.bitrate || 0) - (a.bitrate || 0));
      const hls = all.find((v) => /mpegurl/i.test(v.content_type || '') && v.url)?.url || null;
      // (Videos read from the player itself have only its HLS playlist.)
      if (!vs.length && !hls) return null;
      const variants = vs.map((v) => {
        const r = v.url.match(/\/(\d+)x(\d+)\//);
        return { url: v.url, br: v.bitrate || 0, w: r ? +r[1] : 0, h: r ? +r[2] : 0 };
      });
      const top = variants[0] || { w: 0, h: 0, br: 0 };
      const gif = m.type === 'animated_gif';
      const label = gif ? 'GIF' : top.h ? `${Math.min(top.w, top.h)}p${hls ? '+' : ''}` : hls ? 'HLS' : '';
      const dur = (m.video_info?.duration_millis || 0) / 1000;
      const est = top.br ? MG.est({ vbps: top.br, abps: gif ? 0 : 128000, w: top.w, h: top.h, dur }) : null;
      return MG.item({ ...base, kind: 'video', thumb, label, est, source: { type: 'x', variants, hls, gif } });
    }).filter(Boolean);
  }

  async function syndication(id) {
    const token = ((Number(id) / 1e15) * Math.PI).toString(36).replace(/(0+|\.)/g, '');
    const j = await MG.bgFetchJson(`https://cdn.syndication.twimg.com/tweet-result?id=${id}&token=${token}&lang=en`);
    if (!j || j.__typename === 'TweetTombstone' || !(j.mediaDetails?.length || j.quoted_tweet?.mediaDetails?.length)) {
      throw new Error('not in the public API (age-restricted or protected)');
    }
    const main = j.mediaDetails?.length ? j : j.quoted_tweet?.mediaDetails?.length ? j.quoted_tweet : j;
    const t = { id: main.id_str || id, author: main.user?.screen_name, media: main.mediaDetails || [], text: main.text };
    remember(t.id, t.author, t.media, null, t.text);
    return t;
  }

  // ---- From the player itself: posts whose data carries no media (age-restricted ones, lately).
  // The video's poster holds its media id; the HLS playlist the player loaded has the same id in
  // its path. Only works once the player has loaded the video (it autoplays, or press play).
  const articleFor = (id) => {
    const arts = [...document.querySelectorAll('article')];
    return arts.find((a) => tweetIdFromArticle(a) === id) || (idFromUrl(location.pathname) === id ? arts[0] : null);
  };
  // Playlists X's player requested, as the hook saw them (complete), plus the browser's request
  // list (for tabs opened before MediaGrab, where the hook came late).
  const playlists = new Map(); // url -> time requested (ms since page load)
  MG.onUrl = (url, t) => { if (/^https:\/\/video\.twimg\.com\//.test(url)) playlists.set(url, Math.max(playlists.get(url) || 0, Number(t) || performance.now())); };

  function fromPlayer(id) {
    const art = articleFor(id);
    if (!art) return null;
    for (const e of performance.getEntriesByType('resource')) if (/^https:\/\/video\.twimg\.com\/.+\.m3u8(\?|$)/.test(e.name) && !playlists.has(e.name)) playlists.set(e.name, e.startTime);
    const entries = [...playlists].filter(([u]) => /\.m3u8(\?|#|$)/.test(u)).map(([name, startTime]) => ({ name, startTime }));
    const isMaster = (u) => /\/pl\/[^/]+\.m3u8/.test(u) && !/\/(avc1|hevc|mp4a|vp09)\//.test(u);
    const midOf = (poster) => (String(poster || '').match(/_thumb\/(\d+)\//) || [])[1] || null;
    // Media ids of every video on the page that has one: an id-less video (custom thumbnail) can
    // only take a playlist none of them owns.
    const known = new Set([...document.querySelectorAll('video')].map((v) => midOf(v.poster)).filter(Boolean));
    const owned = (u) => [...known].some((m) => u.includes(`/${m}/`));
    // A video's box: X's player wrapper, else the <video>'s parent. Its images are the poster or
    // first frame, never a photo.
    const boxes = new Set();
    for (const b of art.querySelectorAll('[data-testid="videoPlayer"], [data-testid="videoComponent"]')) boxes.add(b);
    for (const v of art.querySelectorAll('video')) if (![...boxes].some((b) => b.contains(v))) boxes.add(v.parentElement || v);
    for (const p of art.querySelectorAll('[data-testid="playButton"]')) if (![...boxes].some((b) => b.contains(p))) boxes.add(p.parentElement?.parentElement || p.parentElement || p);
    const inVideo = (el) => [...boxes].some((b) => b.contains(el));
    const quoted = (el) => !!el.closest('[data-testid="quoteTweet"]');
    const media = [];
    const claimed = new Set();
    let unplayed = 0;
    for (const box of boxes) {
      if (quoted(box)) continue;
      const v = box.tagName === 'VIDEO' ? box : box.querySelector('video');
      const poster = v?.poster || box.querySelector('img')?.src || '';
      const src = v ? v.currentSrc || v.src || '' : '';
      const dur = v && Number.isFinite(v.duration) ? v.duration * 1000 : 0;
      if (/^https:\/\/video\.twimg\.com\/.+\.mp4/i.test(src)) {
        media.push({ type: /tweet_video/.test(src) ? 'animated_gif' : 'video', media_url_https: poster, video_info: { duration_millis: dur, variants: [{ content_type: 'video/mp4', url: src, bitrate: 0 }] } });
        continue;
      }
      // No <video> yet (only its poster and a play button): not loaded.
      if (!v) { unplayed++; continue; }
      const mid = midOf(poster);
      // Its playlists: by media id; without one, the newest master no other video owns or took.
      let mine = mid ? entries.filter((e) => e.name.includes(`/${mid}/`)) : entries.filter((e) => isMaster(e.name) && !owned(e.name) && !claimed.has(e.name));
      mine = mine.sort((a, b) => b.startTime - a.startTime).map((e) => e.name);
      const master = mine.find(isMaster) || mine.sort((a, b) => (Number((b.match(/\/\d+x(\d+)\//) || [])[1]) || 0) - (Number((a.match(/\/\d+x(\d+)\//) || [])[1]) || 0))[0];
      if (master) { claimed.add(master); media.push({ type: 'video', media_url_https: poster, video_info: { duration_millis: dur, variants: [{ content_type: 'application/x-mpegURL', url: master }] } }); }
      else unplayed++;
    }
    // Photos: the post's own images (pbs.twimg.com/media/<id>), at original size. Not a video's
    // poster or first frame, avatars, link-card images, nor a quoted post's photos.
    const seenImg = new Set();
    for (const img of art.querySelectorAll('img[src*="pbs.twimg.com/media/"]')) {
      if (quoted(img) || inVideo(img)) continue;
      let u;
      try { u = new URL(img.currentSrc || img.src); } catch { continue; }
      const key = u.pathname.replace(/\.\w+$/, '');
      if (seenImg.has(key)) continue;
      seenImg.add(key);
      const ext = (u.pathname.match(/\.(\w+)$/) || [])[1] || u.searchParams.get('format') || 'jpg';
      media.push({ type: 'photo', media_url_https: `${u.origin}${key}.${ext}` });
    }
    if (!media.length) return unplayed ? { unplayed } : null;
    // Author and text for the file name, as for other X videos: the post's own link
    // (/username/status/id) names the author; the text from the post's text block.
    const link = [...art.querySelectorAll('a[href*="/status/"]')].map((a) => a.getAttribute('href') || '').find((h) => idFromUrl(h) === id) || (idFromUrl(location.pathname) === id ? location.pathname : '');
    const author = (link.match(/^\/([^/]+)\/status/) || [])[1] ||
      (art.querySelector('[data-testid="User-Name"] a[href^="/"]')?.getAttribute('href') || '').replace(/^\//, '').split('/')[0] || undefined;
    const text = (art.querySelector('[data-testid="tweetText"]') || art.querySelector('div[lang]'))?.innerText?.trim() || '';
    // Not cached: read again each time (a video not loaded yet shows up once it has).
    const c = cache.get(id);
    return { id, author: c?.author || (author && author !== 'i' ? author : undefined), media, text: c?.text || text, unplayed };
  }

  async function resolve(id) {
    let t = cache.get(id);
    if (!t?.media.length) {
      const q = t?.quotedId && cache.get(t.quotedId);
      const pl = q?.media.length ? null : fromPlayer(id);
      if (q?.media.length) t = q;
      else if (pl?.media?.length) t = pl;
      else {
        // Your logged-in session first (sees age-restricted posts), then the public API.
        const errs = [];
        let got = null;
        try { got = await graphql(id); } catch (e) { errs.push(`logged-in API: ${e.message}`); }
        if (!got) { try { got = await syndication(id); } catch (e) { errs.push(`public API: ${e.message}`); } }
        if (got) t = got;
        else if (pl?.unplayed) throw new Error("This video hasn't loaded yet: press play for a second, then try again.");
        else throw new Error(`Couldn't get this post's media (${errs.join('; ')}). Reload the page with the post open and try again.`);
      }
    }
    return {
      postId: id,
      author: t?.author ? `@${t.author}` : '',
      title: (t?.text || '').slice(0, 140),
      items: t ? itemsFor(t) : [],
      error: t?.media.length ? undefined : 'No media in this post',
      // Read from the page and a video in it hasn't loaded yet: say so (it appears once it has).
      note: t?.unplayed ? `${t.unplayed} more video${t.unplayed > 1 ? 's' : ''} in this post ${t.unplayed > 1 ? "haven't" : "hasn't"} loaded yet: press play, then reopen MediaGrab.` : undefined,
    };
  }

  const tweetIdFromArticle = (art) => {
    const a = art.querySelector('a[href*="/status/"] time')?.closest('a') || art.querySelector('a[href*="/status/"]');
    return idFromUrl(a?.getAttribute('href'));
  };

  const safe = (id) => resolve(id).catch((e) => ({ postId: id, items: [], error: e.message }));

  MG.list = async () => {
    const here = idFromUrl(location.pathname);
    const ids = here ? [here] : MG.visible([...document.querySelectorAll('article')]).map(tweetIdFromArticle);
    const out = await Promise.all([...new Set(ids.filter(Boolean))].map(safe));
    return here ? out : out.filter((p) => p.items.length);
  };

  MG.context = async ({ linkUrl }) => {
    let id = idFromUrl(linkUrl);
    if (!id) {
      const art = MG.contextPath().find((el) => el.tagName === 'ARTICLE');
      id = art && tweetIdFromArticle(art);
    }
    id ||= idFromUrl(location.pathname);
    if (!id) throw new Error('Could not find a post here');
    return [await resolve(id)];
  };
})();
