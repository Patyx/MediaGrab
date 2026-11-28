// Video streams on any page (sites MediaGrab has no extractor for). Players built on hls.js /
// dash.js / Shaka show the video as a blob: URL, but the playlist they fetched is still listed in
// the page's resource timing. collectStreams runs inside the page (scripting.executeScript, so it
// must stay self-contained); the playlist then goes to yt-dlp with the page as Referer, which
// downloads the segments (decrypting AES-128) and remuxes them to MP4.

export function collectStreams() {
  const out = { title: document.title || '', page: location.href, streams: [] };
  const seen = new Set();
  const add = (u, kind, extra = {}) => {
    let a;
    try { a = new URL(u, location.href).href; } catch { return; }
    if (!/^https?:/i.test(a) || seen.has(a)) return;
    seen.add(a);
    out.streams.push({ url: a, kind, ...extra });
  };
  const kindOf = (u) => (/\.m3u8(\?|#|$)/i.test(u) || /[?&](format|type)=m?3u8/i.test(u) ? 'hls' : /\.mpd(\?|#|$)/i.test(u) ? 'dash' : 'file');
  for (const v of document.querySelectorAll('video')) {
    const srcs = [v.currentSrc, v.src, ...[...v.querySelectorAll('source')].map((s) => s.src)].filter(Boolean);
    for (const s of srcs) if (!s.startsWith('blob:')) add(s, kindOf(s), { w: v.videoWidth || 0, h: v.videoHeight || 0 });
  }
  for (const e of performance.getEntriesByType('resource')) {
    const n = e.name;
    const k = kindOf(n);
    if (k !== 'file') add(n, k);
    else if (/\.(mp4|m4v|webm|mov)(\?|#|$)/i.test(n) && ['video', 'other', 'xmlhttprequest', 'fetch'].includes(e.initiatorType) && !/(seg|frag|chunk|init)[-_]?\d/i.test(n)) add(n, 'file');
  }
  // Master playlists first (they list every quality), then the rest in the order they loaded.
  const rank = (s) => (s.kind === 'hls' && /master|index|playlist|manifest/i.test(s.url) ? 0 : s.kind === 'hls' || s.kind === 'dash' ? 1 : 2);
  out.streams.sort((a, b) => rank(a) - rank(b));
  return out;
}

// Short label for a stream URL: its file name (or the folder above a generic one like index.m3u8).
export function streamLabel(url) {
  try {
    const parts = new URL(url).pathname.split('/').filter(Boolean);
    let name = decodeURIComponent(parts.pop() || '');
    if (/^(index|master|playlist|manifest|prog_index)\.(m3u8|mpd)$/i.test(name) && parts.length) name = `${decodeURIComponent(parts.pop())}/${name}`;
    return name.length > 60 ? `…${name.slice(-58)}` : name;
  } catch {
    return url;
  }
}

// What the page's script returned, from every frame it ran in (top frame first).
export async function streamsInTab(tabId) {
  const run = (allFrames) => chrome.scripting.executeScript({ target: { tabId, allFrames }, func: collectStreams });
  let res;
  try { res = await run(true); } catch { res = await run(false); }
  const top = res.find((r) => r.frameId === 0)?.result || res[0]?.result || { title: '', page: '', streams: [] };
  const seen = new Set(), streams = [];
  for (const r of res) for (const s of r.result?.streams || []) if (!seen.has(s.url)) { seen.add(s.url); streams.push(s); }
  const rank = (s) => (s.kind === 'hls' && /master|index|playlist|manifest/i.test(s.url) ? 0 : s.kind === 'hls' || s.kind === 'dash' ? 1 : 2);
  streams.sort((a, b) => rank(a) - rank(b));
  return { title: top.title, page: top.page, streams };
}
