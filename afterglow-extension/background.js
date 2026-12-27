// Afterglow service worker.
// Finds what is playing (the Spotify desktop app first, then browser tabs),
// turns its artwork into a palette, and saves it to chrome.storage.local.
// Pages and the new tab page redraw whenever that storage changes. Chrome's own
// frame is recolored through the companion theme in the frame folder.

importScripts('art.js');

const DEFAULTS = { enabled: true, track: null };
// Worn while Afterglow is on and nothing is playing.
const IDLE = { primary: '#a78bfa', secondary: '#60a5fa', tertiary: '#f472b6' };

const getState = () => chrome.storage.local.get(DEFAULTS);

// ---------------------------------------------------------------- job queues
// Each queue runs its jobs one at a time so reads and writes never interleave.

function createQueue() {
  let tail = Promise.resolve();
  return (job) => {
    tail = tail.then(job).catch((error) => console.warn('[Afterglow]', error));
    return tail;
  };
}
const detect = createQueue();
const toggle = createQueue();
const frame = createQueue();

// --------------------------------------------------------------------- color
// Colors are measured and adjusted in OKLCH, where equal lightness numbers
// look equally light. That keeps a yellow cover and a navy cover equally vivid.

const DEG = 180 / Math.PI;
const clamp = (v, min, max) => Math.min(max, Math.max(min, v));
const hueGap = (a, b) => Math.abs(((a - b + 540) % 360) - 180);

function rgbToOklab(r, g, b) {
  const lin = (c) => {
    c /= 255;
    return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
  };
  const R = lin(r), G = lin(g), B = lin(b);
  const l = Math.cbrt(0.4122214708 * R + 0.5363325363 * G + 0.0514459929 * B);
  const m = Math.cbrt(0.2119034982 * R + 0.6806995451 * G + 0.1073969566 * B);
  const s = Math.cbrt(0.0883024619 * R + 0.2817188376 * G + 0.6299787005 * B);
  return {
    L: 0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s,
    a: 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s,
    b: 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s
  };
}

function oklchToHex(L, C, H) {
  // Lower the chroma until the color fits in sRGB, which preserves its hue.
  for (let c = C; ; c -= 0.005) {
    const chroma = Math.max(c, 0);
    const a = chroma * Math.cos(H / DEG);
    const b = chroma * Math.sin(H / DEG);
    const l = (L + 0.3963377774 * a + 0.2158037573 * b) ** 3;
    const m = (L - 0.1055613458 * a - 0.0638541728 * b) ** 3;
    const s = (L - 0.0894841775 * a - 1.291485548 * b) ** 3;
    const rgb = [
      4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
      -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
      -0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s
    ];
    if (chroma > 0 && rgb.some((v) => v < -0.001 || v > 1.001)) continue;
    return '#' + rgb.map((v) => {
      const u = clamp(v, 0, 1);
      const srgb = u <= 0.0031308 ? 12.92 * u : 1.055 * u ** (1 / 2.4) - 0.055;
      return Math.round(srgb * 255).toString(16).padStart(2, '0');
    }).join('');
  }
}

const vivid = ({ L, C, H }) =>
  oklchToHex(clamp(L, 0.66, 0.8), clamp(C, 0.11, 0.2), H);

function buildPalette(first, second, third) {
  return {
    primary: vivid(first),
    secondary: vivid(second),
    tertiary: vivid(third),
    deep: oklchToHex(0.2, 0.055, first.H)
  };
}

// Groups the cover's pixels into its main colors, exactly as they are, grays
// and creams included, and records how much of the cover each one fills.
function paletteFromPixels(data) {
  const points = [];
  for (let i = 0; i < data.length; i += 8) {
    if (data[i + 3] >= 128) points.push(rgbToOklab(data[i], data[i + 1], data[i + 2]));
  }
  if (!points.length) points.push(rgbToOklab(128, 128, 128));
  const gap = (p, q) => (p.L - q.L) ** 2 + 6 * ((p.a - q.a) ** 2 + (p.b - q.b) ** 2);

  // Start with colors far from each other, then refine them.
  const centers = [points[points.length >> 1]];
  while (centers.length < 14) {
    let far = points[0];
    let best = 0;
    for (let i = 0; i < points.length; i += 3) {
      const d = Math.min(...centers.map((c) => gap(points[i], c)));
      if (d > best) { best = d; far = points[i]; }
    }
    if (best < 0.0016) break;
    centers.push(far);
  }
  let groups;
  for (let pass = 0; pass < 12; pass++) {
    groups = centers.map(() => ({ L: 0, a: 0, b: 0, n: 0 }));
    for (const p of points) {
      let nearest = 0;
      for (let i = 1; i < centers.length; i++) {
        if (gap(p, centers[i]) < gap(p, centers[nearest])) nearest = i;
      }
      const g = groups[nearest];
      g.L += p.L; g.a += p.a; g.b += p.b; g.n++;
    }
    groups.forEach((g, i) => { if (g.n) centers[i] = { L: g.L / g.n, a: g.a / g.n, b: g.b / g.n }; });
  }

  const swatches = centers
    .map(({ L, a, b }, i) => [
      +L.toFixed(3), +Math.hypot(a, b).toFixed(3),
      Math.round((Math.atan2(b, a) * DEG + 360) % 360), +(groups[i].n / points.length).toFixed(3)
    ])
    .filter((s) => s[3] > 0.004)
    .sort((x, y) => y[3] - x[3]);

  // The three colors that stand out most, for the icon, cursor and music card.
  const strong = [...swatches].sort((x, y) => y[1] * y[3] ** 0.35 - x[1] * x[3] ** 0.35);
  const hex = (s) => oklchToHex(s[0], s[1], s[2]);
  return {
    swatches,
    primary: hex(strong[0]),
    secondary: hex(strong[1] || strong[0]),
    tertiary: hex(strong[2] || strong[0]),
    deep: hex([...swatches].sort((x, y) => x[0] - y[0])[0])
  };
}

// Used when a track has no artwork or it cannot be loaded. The same title
// always produces the same colors.
function paletteFromText(text) {
  let hash = 2166136261;
  for (const char of text) {
    hash = Math.imul(hash ^ char.codePointAt(0), 16777619) >>> 0;
  }
  const H = hash % 360;
  const spread = 45 + ((hash >>> 9) % 60);
  return buildPalette(
    { L: 0.74, C: 0.16, H },
    { L: 0.7, C: 0.16, H: (H + spread) % 360 },
    { L: 0.7, C: 0.14, H: (H + 360 - spread) % 360 }
  );
}

// ------------------------------------------------------------------- artwork

async function readArtwork(url) {
  // Host permissions let the extension read cross-origin images directly,
  // so most covers never hit the CORS limits a normal page would.
  const response = await fetch(url, {
    credentials: 'omit',
    signal: AbortSignal.timeout(5000)
  });
  if (!response.ok) throw new Error(`Artwork returned ${response.status}`);
  const bitmap = await createImageBitmap(await response.blob());

  // YouTube's 4:3 thumbnails have black bars above and below. Trim them.
  let usableHeight = bitmap.height;
  if (/\bytimg\.com\//.test(url) && Math.abs(bitmap.width / bitmap.height - 4 / 3) < 0.02) {
    usableHeight = bitmap.width * 9 / 16;
  }
  const side = Math.min(bitmap.width, usableHeight);
  const SIZE = 128;
  const canvas = new OffscreenCanvas(SIZE, SIZE);
  const ctx = canvas.getContext('2d', { willReadFrequently: true });
  ctx.drawImage(
    bitmap,
    (bitmap.width - side) / 2, (bitmap.height - side) / 2, side, side,
    0, 0, SIZE, SIZE
  );
  bitmap.close();

  const palette = paletteFromPixels(ctx.getImageData(0, 0, SIZE, SIZE).data);
  const jpeg = await canvas.convertToBlob({ type: 'image/jpeg', quality: 0.82 });
  const bytes = new Uint8Array(await jpeg.arrayBuffer());
  let binary = '';
  for (const byte of bytes) binary += String.fromCharCode(byte);
  return { palette, thumb: 'data:image/jpeg;base64,' + btoa(binary) };
}

// ----------------------------------------------------------------- detection

// Songs come only from Spotify: the desktop app or its web player.
const isWebPlayer = (tab) => Boolean(tab.url?.startsWith('https://open.spotify.com/'));

// The source is a tab id, 'spotify' for the desktop app, or null.
const getSource = async () => (await chrome.storage.session.get('source')).source ?? null;

async function setSource(source) {
  const previous = await getSource();
  if (typeof previous === 'number' && previous !== source) {
    chrome.tabs.sendMessage(previous, { type: 'unwatch' }).catch(() => {});
  }
  await chrome.storage.session.set({ source });
}

// Asks the tab to report its track now and again whenever it changes.
async function watchTab(tabId) {
  try {
    return await chrome.tabs.sendMessage(tabId, { type: 'watch' });
  } catch {
    try {
      await inject(tabId);
      return await chrome.tabs.sendMessage(tabId, { type: 'watch' });
    } catch {
      return null; // Chrome's own pages and the Web Store do not allow scripts.
    }
  }
}

async function applyTrack(source, playing, found) {
  const title = (found.title || '').trim() || 'Unknown track';
  const artist = (found.artist || '').trim();
  const art = found.art || '';
  const progress = found.progress ?? null;
  const { track } = await getState();

  const same = track && track.source === source && track.title === title &&
    track.artist === artist && track.art === art;
  if (same) {
    return chrome.storage.local.set({ progress, track: { ...track, playing } });
  }

  let visuals = null;
  if (art) {
    try {
      visuals = await readArtwork(art);
    } catch (error) {
      console.info('[Afterglow] Using title colors:', error.message);
    }
  }
  visuals ??= { palette: paletteFromText(title + artist), thumb: '' };
  const from = source === 'spotify' ? 'app' : 'web';
  const next = { source, from, title, artist, art, playing, thumb: visuals.thumb, ...visuals.palette };
  next.scene = AG.pickScene(next);
  await chrome.storage.local.set({ progress, track: next });
}

const applyTab = (tab, found) => applyTrack(tab.id, Boolean(tab.audible), found);

async function findMusic() {
  const { enabled, track } = await getState();
  if (!enabled) return;

  if (desktop?.playing) {
    await setSource('spotify');
    return applyTrack('spotify', true, desktop);
  }

  const source = await getSource();
  const audible = (await chrome.tabs.query({ audible: true }))
    .filter((tab) => isWebPlayer(tab) && !tab.mutedInfo?.muted && !tab.incognito);
  audible.sort((a, b) => (b.id === source) - (a.id === source));
  for (const tab of audible) {
    const found = await watchTab(tab.id);
    if (!found) continue;
    await setSource(tab.id);
    return applyTab(tab, found);
  }

  // Nothing is playing, so the last song stays. The app's own paused song
  // counts only if that is where the last one came from.
  if (desktop && (!track || track.from === 'app' || track.source === 'spotify')) {
    await setSource('spotify');
    return applyTrack('spotify', false, desktop);
  }
  if (!track) return;
  const open = typeof track.source === 'number' && await chrome.tabs.get(track.source).catch(() => null);
  const last = { ...track, playing: false };
  if (!(open && isWebPlayer(open))) {
    last.source = 'spotify'; // The buttons then go to the app.
    await setSource('spotify');
  }
  if (track.playing || last.source !== track.source) {
    await chrome.storage.local.set({ track: last, progress: null });
  }
}

chrome.tabs.onUpdated.addListener((tabId, change) => {
  if ('audible' in change || 'mutedInfo' in change) detect(findMusic);
  if (change.status === 'complete') {
    detect(async () => {
      if (!(await getState()).enabled) return;
      // Covers pages restored by the Back button from before the last toggle.
      await chrome.tabs.sendMessage(tabId, { type: 'ping' })
        .catch(() => inject(tabId)).catch(() => {});
      if (tabId !== await getSource()) return;
      await setSource(null); // The player page was reloaded or left.
      await findMusic();
    });
  }
});

chrome.tabs.onRemoved.addListener((tabId) => {
  detect(async () => {
    if (tabId !== await getSource()) return;
    await setSource(null);
    await findMusic();
  });
});

chrome.runtime.onMessage.addListener((message, sender) => {
  if (message?.type !== 'track' || !sender.tab) return;
  detect(async () => {
    const { enabled } = await getState();
    if (!enabled || sender.tab.id !== await getSource()) return;
    const tab = await chrome.tabs.get(sender.tab.id).catch(() => null);
    if (tab) await applyTab(tab, message.found);
  });
});

// ------------------------------------------------------- Spotify desktop app

const BRIDGE_URL = 'http://127.0.0.1:47823';

// Play, pause and skip, sent to wherever the current song is playing.
chrome.runtime.onMessage.addListener((message) => {
  if (message?.type !== 'control' || !['playpause', 'next', 'previous'].includes(message.action)) return;
  getSource().then((source) => {
    if (source === 'spotify') {
      return fetch(`${BRIDGE_URL}/control`, { method: 'POST', body: JSON.stringify({ action: message.action }) });
    }
    if (typeof source === 'number') return chrome.tabs.sendMessage(source, { type: 'press', action: message.action });
  }).catch((error) => console.info('[Afterglow] Could not reach the player:', error.message));
});

// undefined: not known yet. null: closed or unreachable. Otherwise the song.
let desktop;
let listening = false;

async function listenToSpotify() {
  if (listening) return;
  listening = true;
  let since = '';
  try {
    while ((await getState()).enabled) {
      let reply;
      try {
        // The bridge answers when the song changes, or after 20 seconds. That
        // is also often enough to stop Chrome from suspending this worker.
        const response = await fetch(`${BRIDGE_URL}/now?since=${since}`, {
          cache: 'no-store',
          signal: AbortSignal.timeout(28000)
        });
        reply = await response.json();
      } catch {
        reply = { status: 'missing' };
      }
      since = reply.version ?? '';
      desktop = reply.status === 'waiting' ? undefined : null;
      if (reply.status === 'ok') {
        const { position, duration, at, playing } = reply;
        const progress = duration > 0 ? { position, duration, at, moving: playing } : null;
        desktop = { ...reply, progress };
      }
      await chrome.storage.local.set({ bridge: reply.status });
      await detect(findMusic);
      if (reply.status === 'missing') await new Promise((resolve) => setTimeout(resolve, 5000));
    }
  } finally {
    listening = false;
    desktop = undefined;
  }
}

// ------------------------------------------------------- effects on every tab

const CONTENT = { js: ['art.js', 'page.js', 'content.js'], css: ['content.css'] };

async function inject(tabId) {
  const target = { tabId };
  await chrome.scripting.insertCSS({ target, files: CONTENT.css });
  await chrome.scripting.executeScript({ target, files: CONTENT.js, injectImmediately: true });
}

// Makes open tabs and future tabs match the saved ON or OFF state. While OFF,
// nothing is registered, so new pages load without any Afterglow code.
async function syncTabs() {
  const { enabled } = await getState();
  const registered = (await chrome.scripting.getRegisteredContentScripts()).length > 0;
  if (enabled && !registered) {
    await chrome.scripting.registerContentScripts([
      { id: 'afterglow', matches: ['<all_urls>'], runAt: 'document_start', ...CONTENT }
    ]);
  } else if (!enabled && registered) {
    await chrome.scripting.unregisterContentScripts();
  }

  // content.js draws the effects when ON and erases every trace when OFF.
  const tabs = await chrome.tabs.query({});
  const jobs = tabs.filter((tab) => !tab.discarded).map((tab) => inject(tab.id));
  const limit = new Promise((resolve) => setTimeout(resolve, 1500));
  await Promise.race([Promise.allSettled(jobs), limit]); // Do not wait on a hung tab.

  if (enabled) {
    await chrome.alarms.create('revive', { periodInMinutes: 0.5 });
    listenToSpotify();
    detect(findMusic);
  } else {
    await chrome.alarms.clear('revive');
  }
}

// ------------------------------------------------------ Chrome's window frame

// Chrome keeps only one theme installed at a time, so there is a single theme.
// Its images are drawn here, saved by the bridge, and turning the theme off and
// on makes Chrome read them again.
async function pictures(theme) {
  const png = async (width, height, draw) => {
    const canvas = new OffscreenCanvas(width, height);
    draw(canvas.getContext('2d'));
    const bytes = new Uint8Array(await (await canvas.convertToBlob()).arrayBuffer());
    let binary = '';
    for (let i = 0; i < bytes.length; i += 32768) binary += String.fromCharCode(...bytes.subarray(i, i + 32768));
    return btoa(binary);
  };
  const flat = (L) => (c) => {
    c.fillStyle = `oklch(${L} ${theme.chroma.toFixed(3)} ${theme.a})`;
    c.fillRect(0, 0, 64, 160);
  };
  return {
    frame: await png(2560, 100, (c) => AG.strip(c, 2560, 100, theme)),
    toolbar: await png(64, 160, flat(theme.chromeL)),
    tab: await png(64, 160, flat(Math.max(0.06, theme.chromeL - 0.09)))
  };
}

async function syncFrame() {
  const { enabled, track } = await getState();
  const theme = (await chrome.management.getAll())
    .find((item) => item.type === 'theme' && item.name === 'Afterglow Frame');
  if (!theme) return;
  if (!enabled) {
    if (theme.enabled) await chrome.management.setEnabled(theme.id, false);
    return;
  }

  const look = track || IDLE;
  const scene = look.scene || 'midnight';
  const key = [look.primary, look.secondary, scene, look.title, look.artist, look.thumb?.length].join('|');
  const { painted } = await chrome.storage.session.get('painted');
  if (painted !== key) {
    try {
      await AG.setCover(look.thumb || '').catch(() => {});
      const response = await fetch(`${BRIDGE_URL}/frame`, {
        method: 'POST', body: JSON.stringify(await pictures(AG.theme(look, scene))),
        signal: AbortSignal.timeout(4000)
      });
      if (!response.ok) throw new Error(`Bridge returned ${response.status}`);
      await chrome.storage.session.set({ painted: key });
      if (theme.enabled) await chrome.management.setEnabled(theme.id, false);
    } catch (error) {
      console.info('[Afterglow] Frame keeps its last colors:', error.message);
      if (theme.enabled) return;
    }
  } else if (theme.enabled) {
    return;
  }
  await chrome.management.setEnabled(theme.id, true);
}

chrome.management.onInstalled.addListener((item) => {
  if (item.type === 'theme') frame(syncFrame);
});

// ------------------------------------------------------------ toolbar button

function drawIcon(size, enabled, primary, secondary) {
  const canvas = new OffscreenCanvas(size, size);
  const ctx = canvas.getContext('2d');
  const c = size / 2;
  const disc = (radius, fill) => {
    ctx.beginPath();
    ctx.arc(c, c, radius, 0, Math.PI * 2);
    ctx.fillStyle = fill;
    ctx.fill();
  };
  let fill = '#8a8a92';
  if (enabled) {
    fill = ctx.createLinearGradient(0, 0, size, size);
    fill.addColorStop(0.15, primary);
    fill.addColorStop(0.85, secondary);
  }
  disc(size * 0.48, fill);
  disc(size * 0.3, '#16151c');
  disc(size * 0.13, fill);
  return ctx.getImageData(0, 0, size, size);
}

async function paintAction() {
  const { enabled, track } = await getState();
  const { primary, secondary } = track || IDLE;
  const imageData = {};
  for (const size of [16, 32, 48]) {
    imageData[size] = drawIcon(size, enabled, primary, secondary);
  }
  await Promise.all([
    chrome.action.setIcon({ imageData }),
    chrome.action.setBadgeText({ text: enabled ? 'ON' : 'OFF' }),
    chrome.action.setBadgeBackgroundColor({ color: enabled ? '#1f7a4d' : '#5c5c66' }),
    chrome.action.setBadgeTextColor({ color: '#ffffff' }),
    chrome.action.setTitle({
      title: enabled ? 'Afterglow is on. Click to turn off.' : 'Afterglow is off. Click to turn on.'
    })
  ]);
}

chrome.action.onClicked.addListener(() => {
  toggle(async () => {
    // Saving the state is what switches open tabs, so it happens first.
    await chrome.storage.local.set({ enabled: !(await getState()).enabled });
    await syncTabs();
  });
});

chrome.storage.onChanged.addListener((changes, area) => {
  if (area !== 'local' || !(changes.enabled || changes.track)) return;
  paintAction();
  frame(syncFrame);
  frame(rememberLook); // The same queue, since both draw with the cover.
});

// ------------------------------------------------- the new tab's first frame

// A new tab can only read localStorage before it first paints, and this worker
// cannot write there. So each new song's colors and scene are handed to a
// hidden page that saves them, ready before the next tab is ever opened.
async function rememberLook() {
  const { enabled, track } = await getState();
  if (!enabled) return;
  const data = track || IDLE;
  await AG.setCover(data.thumb || '').catch(() => {});
  const theme = AG.theme(data, data.scene || 'midnight');
  const canvas = new OffscreenCanvas(720, 450);
  const ctx = canvas.getContext('2d');
  ctx.fillStyle = theme.bg;
  ctx.fillRect(0, 0, 720, 450);
  AG.backdrop(ctx, 720, 450, 3, theme, 'tab');
  const bytes = new Uint8Array(await (await canvas.convertToBlob({ type: 'image/jpeg', quality: 0.7 })).arrayBuffer());
  let binary = '';
  for (let i = 0; i < bytes.length; i += 32768) binary += String.fromCharCode(...bytes.subarray(i, i + 32768));
  const kept = ['bg', 'field', 'text', 'muted', 'line', 'head', 'btn', 'btnText', 'font'];

  await chrome.offscreen.createDocument({
    url: 'remember.html', reasons: ['LOCAL_STORAGE'],
    justification: 'Saves the current song colors for the new tab page.'
  }).catch(() => {}); // It is already open.
  await chrome.runtime.sendMessage({
    type: 'remember',
    look: JSON.stringify(Object.fromEntries(kept.map((name) => [name, theme[name]]))),
    first: 'data:image/jpeg;base64,' + btoa(binary)
  }).catch(() => {});
}

// ----------------------------------------------------------------- lifecycle

// The last song is kept across restarts. Its tab id means nothing by then.
async function rememberLast() {
  await setSource(null);
  const { track } = await getState();
  if (!track) return;
  const from = track.from ?? (track.source === 'spotify' ? 'app' : null);
  // Without an origin it was saved by an older version and may be a video.
  await chrome.storage.local.set({
    progress: null, track: from ? { ...track, from, source: 'spotify', playing: false } : null
  });
}

async function start() {
  await detect(rememberLast);
  await toggle(syncTabs);
  await frame(syncFrame);
}
chrome.runtime.onInstalled.addListener(start);
chrome.runtime.onStartup.addListener(start);

// If Chrome suspends this worker, the alarm wakes it and listening resumes.
chrome.alarms.onAlarm.addListener(listenToSpotify);
listenToSpotify();
paintAction();
