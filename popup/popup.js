import { getSettings } from '../lib/settings.js';
import { overLimit, fmtSize, fmtRate } from '../lib/compress.js';
import { helperOutdated } from '../lib/helper.js';
import { streamsInTab, streamLabel } from '../lib/streams.js';

const listEl = document.getElementById('list');
const allBtn = document.getElementById('all');
const noticeEl = document.getElementById('notice');
const rows = new Map(); // item key -> { status element, kind, sig }
let items = [];

// Per-video "Compress" toggles (AV1 or HEVC, Settings): key -> { on, touched }. An untouched toggle that was
// pre-ticked by the auto setting sends 'auto' (helper re-checks the real bitrate); one the
// user ticked sends 'force'.
const compressState = new Map();
let compressReady = false; // helper installed, enabled and new enough
const compressMode = (key) => {
  const c = compressState.get(key);
  return c?.on ? (c.touched ? 'force' : 'auto') : null;
};

// Settings and helper status, needed for the compress toggles (loaded in parallel).
const prefsP = getSettings();
const helperP = chrome.runtime.sendMessage({ to: 'sw', type: 'MG_HELPER_STATUS' }).then((r) => (r?.ok ? r.data : null), () => null);

const SITE_NAMES = { reddit: 'Reddit', x: 'X', instagram: 'Instagram', tiktok: 'TikTok', facebook: 'Facebook' };

const el = (tag, cls, text) => {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text != null) e.textContent = text;
  return e;
};

const sw = (msg) => chrome.runtime.sendMessage({ to: 'sw', ...msg });

function showMessage(text) {
  listEl.replaceChildren(el('p', 'muted', text));
}

function render(posts) {
  listEl.replaceChildren();
  items = posts.flatMap((p) => p.items || []);
  if (!posts.length) {
    showMessage("No media found in view. Open a post or scroll one into view and try again. If the page was open before MediaGrab was updated, reload it once.");
    return;
  }
  for (const p of posts) {
    const box = el('section', 'post');
    const head = el('div', 'post-h');
    head.append(el('span', 'site', SITE_NAMES[p.items?.[0]?.site] || ''), el('span', 'author', p.author || p.postId));
    // Several videos in one post: one small button saves them all (into the same folder).
    const vids = (p.items || []).filter((it) => it.kind === 'video');
    if (vids.length > 1) {
      const all = el('button', 'mini post-all', `⬇ All ${vids.length} videos`);
      all.title = "Save every video in this post (the first asks where, the rest follow into the same folder; each row's Compress switch applies)";
      all.onclick = () => download(vids);
      head.append(all);
    }
    box.append(head);
    if (p.title) box.append(el('div', 'title', p.title));
    if (p.error && !p.items?.length) box.append(el('div', 'err-line', p.error));
    if (p.note) box.append(el('div', 'hint', p.note));
    for (const it of p.items || []) box.append(renderItem(it));
    listEl.append(box);
  }
  allBtn.hidden = items.length < 2;
  allBtn.textContent = `Download all (${items.length})`;
  decorate();
}

// "≈ 48 MB · 7.8 Mbps" line (estimate before downloading), when the site tells us.
function estLine(est) {
  const line = el('div', 'est');
  setEst(line, est);
  return line;
}
function setEst(line, est) {
  const parts = [];
  if (est?.bytes) parts.push(est.exact ? fmtSize(est.bytes) : `≈ ${fmtSize(est.bytes)}`);
  if (est?.vkbps) parts.push(fmtRate(est.vkbps));
  line.textContent = parts.join(' · ');
}

function renderItem(it) {
  const row = el('div', 'row');
  // Thumbnail box takes the card's height; the image is cropped to it.
  const thumb = el('div', 'thumb');
  const glyph = it.kind === 'video' ? '▶' : '▣';
  if (it.thumb) {
    const img = el('img');
    img.src = it.thumb;
    img.alt = '';
    img.referrerPolicy = 'no-referrer';
    img.loading = 'lazy';
    img.decoding = 'async';
    img.onerror = () => img.replaceWith(glyph);
    thumb.append(img);
  } else {
    thumb.textContent = glyph;
  }
  const meta = el('div', 'meta');
  const n = it.count > 1 ? ` ${it.index + 1}/${it.count}` : '';
  meta.append(el('div', 'name', `${it.kind === 'video' ? 'Video' : 'Image'}${n}${it.label ? ' · ' + it.label : ''}`));
  const est = estLine(it.est);
  const status = el('div', 'status', '');
  meta.append(est, status);
  const btns = saveButtons(() => download([it]), it.kind === 'video' ? () => download([it], 'audio') : null, it.kind, () => download([it], 'media', true));
  const bar = progressBar();
  rows.set(it.key, { status, kind: it.kind, est, chipSlot: btns.chipSlot, btns, item: it, bar });
  row.append(thumb, meta, btns, bar.el);
  return row;
}

// Compress on/off switch. Shown only when the helper (which does the encoding) is available.
function makeChip(key, initialOn) {
  compressState.set(key, { on: initialOn, touched: false });
  const chip = el('button', 'toggle');
  chip.setAttribute('role', 'switch');
  const track = el('span', 'track');
  track.append(el('span', 'knob'));
  chip.append(track, el('span', 'tlabel', 'Compress'));
  const paint = () => chip.setAttribute('aria-checked', String(compressState.get(key).on));
  prefsP.then((p) => { chip.title = `Re-encode to ${p.codec === 'hevc' ? 'HEVC' : 'AV1 (HEVC on PCs without an AV1 encoder)'} after saving; keeps the original if it saves too little`; });
  chip.onclick = () => {
    const c = compressState.get(key);
    c.on = !c.on;
    c.touched = true;
    paint();
  };
  chip.repaint = paint;
  paint();
  return chip;
}

// Once settings + helper status are known: flag over-limit videos and add the toggles.
async function decorate() {
  const [prefs, helper] = await Promise.all([prefsP, helperP]);
  const canCompress = !!(helper?.installed && prefs.useHelper);
  const outdated = canCompress && helperOutdated(helper.version);
  compressReady = canCompress && !outdated;
  for (const [key, r] of rows) {
    if (r.kind !== 'video' || !r.item) continue;
    const over = overLimit(r.item.est, prefs);
    if (over) {
      r.est.classList.add('over');
      r.est.title = 'Over your bitrate limit: worth compressing';
    }
    if (canCompress && !r.chipSlot.firstChild) {
      // Pre-tick only when the estimate says it's over the limit: an unknown size or resolution
      // stays off (tick it by hand to compress anyway).
      r.chipSlot.append(outdated ? outdatedChip(helper.version) : makeChip(key, !!(prefs.autoCompress && over === true)));
    }
  }
  // Rows restored before we knew compression is available: redraw their status/buttons.
  if (lastStatus) {
    for (const r of rows.values()) r.sig = null;
    applyStatus(lastStatus);
  }
  fetchSizes(prefs);
}

// Ask the servers for exact sizes (no downloading), 4 at a time, and refresh each row.
async function fetchSizes(prefs) {
  const queue = [...rows.entries()].filter(([, r]) => r.item);
  const worker = async () => {
    for (let next; (next = queue.shift());) {
      const [key, r] = next;
      const res = await sw({ type: 'MG_SIZE', item: r.item }).catch(() => null);
      if (!res?.ok || !res.data?.bytes) {
        // Nothing known at all: say so (that's also why Compress isn't pre-ticked).
        if (!r.est.textContent && r.kind === 'video') { r.est.textContent = 'size unknown'; r.est.title = "The site didn't say how big this video is, so it isn't pre-ticked for compression"; }
        continue;
      }
      const est = { ...(r.item.est || {}), bytes: res.data.bytes, exact: true };
      if (est.dur) {
        // Video bitrate from the real size (minus ~128 kbps audio when it's one muxed file).
        const vbytes = res.data.vbytes || Math.max(0, res.data.bytes - (128000 / 8) * est.dur);
        est.vkbps = Math.round((vbytes * 8) / est.dur / 1000);
      }
      r.item.est = est;
      setEst(r.est, est);
      if (r.kind !== 'video') continue;
      const over = overLimit(est, prefs);
      r.est.classList.toggle('over', !!over);
      const c = compressState.get(key);
      if (c && !c.touched) { c.on = !!(prefs.autoCompress && over === true); r.chipSlot.firstChild?.repaint?.(); }
    }
  };
  await Promise.all([worker(), worker(), worker(), worker()]);
}

// Compression needs helper 1.4+: show why it's unavailable instead of failing silently.
function outdatedChip(version) {
  const chip = el('button', 'toggle');
  const track = el('span', 'track');
  track.append(el('span', 'knob'));
  chip.append(track, el('span', 'tlabel', 'Compress'));
  chip.disabled = true;
  chip.title = `The MediaGrab Helper on this PC (${version || 'old version'}) is too old to compress. Run helper\\install.bat again.`;
  return chip;
}

// Big square Save button, a slim full-height Audio button to its right (videos only),
// and a slot under both for the Compress toggle.
function saveButtons(onSave, onAudio, kind = 'video', onQuick = null) {
  const btns = el('div', 'btns');
  const what = kind === 'video' ? 'video' : 'image';
  // Left: "Save…" with the Save dialog (or as set in Settings). Middle, the big one: "Quick save",
  // no dialog, straight into the last folder you saved to (helper) or your download folder (Chrome).
  if (onQuick) {
    const dlg = el('button', 'saveas');
    dlg.title = `Save ${what}… (choose where)`;
    dlg.setAttribute('aria-label', dlg.title);
    dlg.append(el('span', 'ico', '⬇'), el('span', 'lbl', 'Save…'));
    dlg.onclick = onSave;
    btns.append(dlg);
    btns.saveAs = dlg;
    btns.classList.add('has-quick');
  }
  const save = el('button', 'save');
  save.title = onQuick ? `Quick save: no dialog, into the last folder you saved to (with the helper) or your download folder` : `Save ${what}`;
  save.setAttribute('aria-label', save.title);
  save.append(el('span', 'ico', '⬇'), el('span', 'lbl', onQuick ? 'Quick save' : 'Save'));
  save.onclick = onQuick || onSave;
  btns.append(save);
  btns.save = save;
  if (onAudio) {
    const audio = el('button', 'audio');
    audio.title = 'Save audio only';
    audio.setAttribute('aria-label', audio.title);
    audio.append(el('span', 'ico', '♪'), el('span', 'lbl', 'Audio only'));
    audio.onclick = onAudio;
    btns.append(audio);
    btns.audio = audio;
  }
  btns.chipSlot = el('div', 'chip-slot');
  btns.append(btns.chipSlot);
  return btns;
}

function download(list, mode = 'media', quick = false) {
  const compress = {};
  for (const it of list) {
    setStatus(it.key, { state: 'queued', mode });
    if (mode === 'media' && compressMode(it.key)) compress[it.key] = compressMode(it.key);
  }
  sw({ type: 'MG_DOWNLOAD', items: list, mode, compress, quick });
}

const TEXT = {
  queued: () => 'Queued…',
  downloading: (j) => `Downloading${j.pct ? ` ${j.pct}%` : '…'}`,
  merging: (j) => (j.mode === 'audio' ? 'Extracting…' : 'Merging video + audio…'),
  saving: () => 'Saving…',
  compressing: (j) => (j.pct >= 99 ? 'Finishing…' : `Compressing…${j.pct ? ` ${j.pct}%` : ''}${j.kbps ? ` · ${fmtRate(j.kbps)}` : ''}`),
  done: (j) => (j.warning ? `Saved, but ${j.warning}` : 'Saved ✓'),
  error: (j) => `Failed: ${j.error}`,
  cancelled: () => 'Cancelled',
};

// Open (▶ / ↗) or show-in-folder (📁) a saved file: Chrome downloads directly from the
// popup (needs the click), helper saves through the helper.
async function openSaved(j, show) {
  try {
    if (j.downloadId != null) {
      if (show) chrome.downloads.show(j.downloadId);
      else await chrome.downloads.open(j.downloadId);
      return;
    }
    const r = await sw({ type: 'MG_OPEN_SAVED', path: j.path, show });
    if (!r?.ok) throw new Error(r?.error);
  } catch (e) {
    noticeEl.hidden = false;
    noticeEl.textContent = `Couldn't open the file: ${e?.message || 'unknown error'}`;
  }
}

function fileButtons(j, kind) {
  const wrap = el('span', 'file-acts');
  const folder = el('button', 'mini', '📁');
  folder.title = 'Show in folder';
  folder.setAttribute('aria-label', folder.title);
  folder.onclick = () => openSaved(j, true);
  wrap.append(folder);
  return wrap;
}

// A saved video that wasn't compressed gets a "Compress" button for the saved file.
function offerCompressLater(r, key, j) {
  if (!r.chipSlot || !compressReady || !j.path || /^(HEVC|AV1)/.test(j.note || '')) {
    if (r.chipSlot && /^(HEVC|AV1)/.test(j.note || '')) r.chipSlot.replaceChildren();
    return;
  }
  const btn = el('button', 'compress-now', '⇣ Compress');
  btn.title = 'Compress the saved file now (AV1 or HEVC as in Settings; keeps the original if it saves too little)';
  btn.onclick = () => {
    btn.disabled = true;
    sw({ type: 'MG_COMPRESS_FILE', key, path: j.path }).catch(() => {});
  };
  r.chipSlot.replaceChildren(btn);
}

// After saving, the Save (or Audio) button becomes Play / Open for the saved file.
function turnToPlay(btn, j, kind) {
  if (!btn) return;
  const image = kind === 'image';
  btn.replaceChildren(el('span', 'ico', image ? '↗' : '▶'), el('span', 'lbl', image ? 'Open' : 'Play'));
  btn.title = image ? 'Open the saved image' : j.mode === 'audio' ? 'Play the saved audio' : 'Play the saved video';
  btn.setAttribute('aria-label', btn.title);
  btn.classList.add('played');
  btn.onclick = () => openSaved(j, false);
}

// Thin progress bar along the bottom of a row: blue while downloading, then orange
// sweeping over it while compressing. Fades out when the job is finished.
function progressBar() {
  const elBar = el('div', 'pbar');
  const dl = el('i', 'dl');
  const cp = el('i', 'cp');
  elBar.append(dl, cp);
  return { el: elBar, dl, cp };
}

const ACTIVE = new Set(['queued', 'downloading', 'merging', 'saving', 'compressing']);
function setBar(bar, j) {
  if (!bar) return;
  const st = j.state;
  const dl = st === 'downloading' ? j.pct || 0 : st === 'queued' ? 0 : 100;
  const cp = st === 'compressing' ? j.pct || 0 : st === 'done' && j.note && /^(HEVC|AV1)|stopped early|only saved/.test(j.note) ? 100 : 0;
  bar.dl.style.width = `${dl}%`;
  bar.cp.style.width = `${cp}%`;
  bar.el.classList.toggle('on', ACTIVE.has(st));
  bar.el.classList.toggle('pending', st === 'queued' || (st === 'downloading' && !j.pct));
}

function setStatus(key, j) {
  const r = rows.get(key);
  if (!r) return;
  const sig = JSON.stringify(j);
  if (r.sig === sig) return; // unchanged: skip the DOM work
  r.sig = sig;
  setBar(r.bar, j);
  const s = r.status;
  const done = j.state === 'done';
  let text = (j.via === 'yt-dlp' ? 'yt-dlp · ' : '') + (j.mode === 'audio' ? 'Audio: ' : '') + (TEXT[j.state] || (() => j.state))(j);
  if (done && j.size) text += ` · ${fmtSize(j.size)}`;
  if (done && j.note) text += ` · ${j.note}`;
  s.replaceChildren(el('span', '', text));
  if (ACTIVE.has(j.state) && j.jobId) {
    // Red ✕: cancel the download / compression.
    const x = el('button', 'cancel', '✕');
    x.title = j.state === 'compressing' ? 'Cancel compression (keeps the original)' : 'Cancel';
    x.setAttribute('aria-label', x.title);
    x.onclick = () => { x.disabled = true; sw({ type: 'MG_CANCEL', jobId: j.jobId }).catch(() => {}); };
    s.append(x);
  }
  if (done && (j.path || j.downloadId != null)) {
    s.append(fileButtons(j, r.kind));
    turnToPlay(j.mode === 'audio' ? r.btns?.audio : r.btns?.save, j, r.kind);
    if (r.kind === 'video' && j.mode !== 'audio') offerCompressLater(r, key, j);
  }
  if (j.state === 'compressing' && r.chipSlot) r.chipSlot.replaceChildren();
  s.className = 'status' + (j.state === 'error' ? ' err' : done ? (j.warning ? ' warn' : ' ok') : '');
}

let lastStatus = null;
function applyStatus(data) {
  lastStatus = data;
  for (const j of data?.jobs || []) setStatus(j.key, j); // later jobs for the same key win
  showProblems(data);
}

// What the red "!" on the toolbar icon means: failed downloads / compressions (from any page,
// until dismissed) and the last error that wasn't tied to a file (e.g. a right-click with no media).
function showProblems(data) {
  const failed = (data?.failed || []).filter((j) => !rows.has(j.key) || !rows.get(j.key).status.textContent);
  const lines = [...(data?.lastError ? [data.lastError] : []), ...failed.map((j) => `${j.name || 'Download'}: ${j.error || 'failed'}`)];
  const anyFailed = lines.length || (data?.failed || []).length;
  noticeEl.hidden = !anyFailed;
  if (!anyFailed) { noticeEl.replaceChildren(); return; }
  const head = el('div', 'notice-h');
  head.append(el('b', '', (data?.failed || []).length + (data?.lastError ? 1 : 0) > 1 ? 'These failed:' : 'This failed:'));
  const dis = el('button', 'mini', 'Dismiss');
  dis.title = 'Clear the red "!" on the toolbar icon';
  dis.onclick = () => { sw({ type: 'MG_CLEAR_ERRORS' }).catch(() => {}); noticeEl.hidden = true; };
  head.append(dis);
  const ul = el('ul');
  for (const t of lines.length ? lines : ['A download on this page failed: see its row below.']) ul.append(el('li', '', t));
  noticeEl.replaceChildren(head, ul);
}

chrome.runtime.onMessage.addListener((msg) => {
  if (msg?.to === 'popup' && msg.type === 'MG_STATUS') applyStatus(msg.data);
});

allBtn.onclick = () => download(items);
document.getElementById('settings').onclick = () => chrome.runtime.openOptionsPage();
// ↻: forget finished jobs (saved, failed, cancelled) and the red "!", then look at the page afresh.
document.getElementById('refresh').onclick = async () => {
  await sw({ type: 'MG_RESET' }).catch(() => {});
  location.reload();
};
document.getElementById('folder').onclick = () => sw({ type: 'MG_OPEN_FOLDER' }).catch(() => {});

// ---------------------------------------------------------------- yt-dlp panel

const domainOf = (url) => new URL(url).hostname.split('.').slice(-2).join('.');

function ytdlp(url, audio, key, height = null, quick = false) {
  // Cookie access for this site (asked once per site; must run inside the click).
  const compress = audio ? null : compressMode(key);
  chrome.permissions.request({ origins: [`*://*.${domainOf(url)}/*`] })
    .catch(() => false)
    .finally(() => {
      setStatus(key, { state: 'queued', via: 'yt-dlp', mode: audio ? 'audio' : 'media' });
      sw({ type: 'MG_YTDLP', url, audio, key, height, compress, quick });
    });
}

const STANDARD = [2160, 1440, 1080, 720, 480, 360];
const qLabel = (h) => `${h}p${h >= 2160 ? ' (4K)' : h >= 1440 ? ' (2K)' : ''}`;

// Fill the quality dropdown: preselect the remembered quality, or the highest one below it.
// Also shows the size/bitrate estimate for the selected quality and pre-ticks compression.
async function fillQualities(sel, hint, est, chip, key, url) {
  const [store, r, prefs] = await Promise.all([
    chrome.storage.local.get('ytQuality').catch(() => ({})),
    sw({ type: 'MG_YTDLP_PROBE', url }).catch((e) => ({ ok: false, error: e.message })),
    prefsP,
  ]);
  const preferred = Number(store.ytQuality) || 0; // 0 = best available
  const found = r?.ok ? r.data.qualities : [];
  const estimates = (r?.ok && r.data.estimates) || {};
  const list = found.length ? found : STANDARD;
  sel.replaceChildren(...list.map((h) => new Option(qLabel(h), String(h))));
  let pick = list[0];
  if (preferred) {
    pick = list.find((h) => h <= preferred) ?? list[list.length - 1];
    if (found.length && pick !== preferred) hint.textContent = `${qLabel(preferred)} isn't available, picked ${qLabel(pick)}`;
  }
  sel.value = String(pick);
  sel.disabled = false;
  if (!found.length) hint.textContent = r?.ok ? 'No video qualities listed; yt-dlp will pick the closest.' : `Couldn't list qualities: ${r?.error || 'unknown error'}`;
  const showEst = () => {
    const e = estimates[sel.value];
    setEst(est, e);
    const over = overLimit(e, prefs);
    est.classList.toggle('over', !!over);
    const c = compressState.get(key);
    if (c && !c.touched) { c.on = !!(prefs.autoCompress && over === true); chip?.repaint(); }
  };
  showEst();
  sel.onchange = () => {
    hint.textContent = '';
    chrome.storage.local.set({ ytQuality: Number(sel.value) }).catch(() => {});
    showEst();
  };
}

// Other sites: the video streams the page's player loaded (HLS / DASH playlists, plain files),
// downloaded with yt-dlp through the helper, the page as Referer.
async function renderStreams(tab, helper, found) {
  const box = el('section', 'post');
  const head = el('div', 'post-h');
  head.append(el('span', 'site', 'Video on this page'), el('span', 'author', new URL(tab.url).hostname.replace(/^www\./, '')));
  box.append(head);
  if (found.title || tab.title) box.append(el('div', 'title', found.title || tab.title));
  if (!helper?.installed) {
    const p = el('div', 'status', `Found ${found.streams.length} video stream(s). Downloading them needs the MediaGrab Helper. `);
    const a = el('a', '', 'How?');
    a.href = '#';
    a.onclick = (e) => { e.preventDefault(); chrome.runtime.openOptionsPage(); };
    p.append(a);
    box.append(p);
    listEl.append(box);
    return;
  }
  const prefs = await prefsP;
  compressReady = !!(prefs.useHelper && !helperOutdated(helper.version));
  // Helper 1.8.0+ sends the page as Referer, which many stream servers require.
  const [ma, mi] = String(helper.version || '0').split('.').map(Number);
  if (ma < 1 || (ma === 1 && mi < 8)) box.append(el('div', 'hint', `Helper ${helper.version} doesn't send the page as Referer; some servers refuse without it. Run helper\\install.bat again for 1.8.0.`));
  for (const s of found.streams.slice(0, 6)) {
    const key = `stream:${s.url}`;
    const go = (audio, quick) => {
      setStatus(key, { state: 'queued', via: 'yt-dlp', mode: audio ? 'audio' : 'media' });
      sw({ type: 'MG_STREAM', url: s.url, referer: tab.url, title: found.title || tab.title, key, audio, quick, compress: audio ? null : compressMode(key) });
    };
    const row = el('div', 'row');
    const meta = el('div', 'meta');
    const kind = s.kind === 'hls' ? 'HLS stream' : s.kind === 'dash' ? 'DASH stream' : 'Video file';
    const nm = el('div', 'name', `${kind} · ${streamLabel(s.url)}`);
    nm.title = s.url;
    const status = el('div', 'status', '');
    meta.append(nm, el('div', 'est', s.h ? `${s.h}p` : ''), status);
    const r0 = { status, kind: 'video', bar: progressBar() };
    rows.set(key, r0);
    const btns = saveButtons(() => go(false, false), () => go(true, false), 'video', () => go(false, true));
    r0.btns = btns;
    r0.chipSlot = btns.chipSlot;
    if (prefs.useHelper) btns.chipSlot.append(helperOutdated(helper.version) ? outdatedChip(helper.version) : makeChip(key, false));
    row.append(el('div', 'thumb', '▶'), meta, btns, r0.bar.el);
    box.append(row);
  }
  listEl.append(box);
}

async function renderYtdlp(tab, helper) {
  const box = el('section', 'post');
  const head = el('div', 'post-h');
  head.append(el('span', 'site', 'yt-dlp'), el('span', 'author', new URL(tab.url).hostname.replace(/^www\./, '')));
  box.append(head);
  if (tab.title) box.append(el('div', 'title', tab.title));
  if (!helper?.installed) {
    const p = el('div', 'status', 'Install the MediaGrab Helper to download from this page with yt-dlp. ');
    const a = el('a', '', 'How?');
    a.href = '#';
    a.onclick = (e) => { e.preventDefault(); chrome.runtime.openOptionsPage(); };
    p.append(a);
    box.append(p);
    listEl.append(box);
    return;
  }
  const key = `ytdlp:${tab.url}`;
  const row = el('div', 'row');
  const meta = el('div', 'meta');
  meta.append(el('div', 'name', 'Video on this page'));
  const sel = el('select', 'quality');
  sel.title = 'Video quality';
  sel.disabled = true;
  sel.append(new Option('Finding qualities…', ''));
  const hint = el('div', 'hint', '');
  const est = el('div', 'est', '');
  const status = el('div', 'status', '');
  meta.append(sel, hint, est, status);
  const row0 = { status, kind: 'video', bar: progressBar() };
  rows.set(key, row0);
  const btns = saveButtons(
    () => ytdlp(tab.url, false, key, sel.value ? Number(sel.value) : null),
    () => ytdlp(tab.url, true, key),
    'video',
    () => ytdlp(tab.url, false, key, sel.value ? Number(sel.value) : null, true),
  );
  row0.btns = btns;
  row0.chipSlot = btns.chipSlot;
  const prefs = await prefsP;
  compressReady = !!(prefs.useHelper && helper?.installed && !helperOutdated(helper.version));
  let chip = null;
  if (prefs.useHelper) {
    chip = helperOutdated(helper.version) ? null : makeChip(key, false);
    btns.chipSlot.append(chip || outdatedChip(helper.version));
  }
  fillQualities(sel, hint, est, chip, key, tab.url);
  row.append(el('div', 'thumb', '▶'), meta, btns, row0.bar.el);
  box.append(row);
  listEl.append(box);
}

(async () => {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  const statusP = sw({ type: 'MG_STATUS_GET' }).catch(() => null);
  const res = await sw({ type: 'MG_LIST_TAB', tabId: tab.id }).catch((e) => ({ ok: false, error: e.message }));
  if (!res?.ok) {
    showMessage(res?.error || 'Something went wrong.');
  } else if (!res.data.unsupported) {
    render(res.data.posts); // native sites never fall back to yt-dlp
  } else if (/^https?:/.test(tab.url || '')) {
    listEl.replaceChildren();
    const helper = await helperP;
    // Streams the page's own player loaded first (blob: videos, HLS), then yt-dlp's page extractor.
    const found = await streamsInTab(tab.id).catch(() => null);
    if (found?.streams?.length) await renderStreams(tab, helper, found);
    await renderYtdlp(tab, helper);
  } else {
    showMessage('Open a page with a video to download it.');
  }
  const st = await statusP;
  if (st?.ok) applyStatus(st.data);
})();
