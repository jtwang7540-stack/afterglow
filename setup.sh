bash <<'AFTERGLOW_SETUP'
set -euo pipefail
DIR="$HOME/afterglow-extension"
LABEL="com.afterglow.spotify"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

# Apple's Python if the command line tools are installed, otherwise any other.
if xcode-select -p >/dev/null 2>&1 && [ -x /usr/bin/python3 ]; then
  PYTHON=/usr/bin/python3
else
  PYTHON="$(type -ap python3 | grep -v '^/usr/bin/' | head -n 1 || true)"
fi
if [ -z "$PYTHON" ]; then
  echo "Python 3 is needed. Run: xcode-select --install  and then run this again."
  exit 1
fi

mkdir -p "$DIR/frame" "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
cd "$DIR"

cat > manifest.json <<'AFTERGLOW_FILE'
{
  "manifest_version": 3,
  "name": "Afterglow",
  "version": "4.16.0",
  "description": "Themes every website with scenes and colors from the song playing in the Spotify app or a tab. Click the icon to turn it on or off.",
  "minimum_chrome_version": "121",
  "permissions": ["alarms", "management", "offscreen", "scripting", "search", "storage"],
  "host_permissions": ["<all_urls>"],
  "background": { "service_worker": "background.js" },
  "action": { "default_title": "Afterglow" },
  "chrome_url_overrides": { "newtab": "newtab.html" }
}
AFTERGLOW_FILE

cat > background.js <<'AFTERGLOW_FILE'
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
AFTERGLOW_FILE

cat > art.js <<'AFTERGLOW_FILE'
// Afterglow artwork: every scene and object, drawn in code. Shared by web pages,
// the new tab page and the window frame.

globalThis.AG ||= (() => {
  const TAU = Math.PI * 2;

  function seeded(n) { // Repeatable randomness, so a song always looks the same.
    return () => {
      n = (n + 0x6d2b79f5) | 0;
      let t = Math.imul(n ^ (n >>> 15), 1 | n);
      t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
      return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
    };
  }
  function hash(text) {
    let h = 2166136261;
    for (const ch of text) h = Math.imul(h ^ ch.codePointAt(0), 16777619) >>> 0;
    return h;
  }

  // ---------------------------------------------------------------- colors

  function hueOf(hex) {
    const [r, g, b] = hex.match(/[0-9a-f]{2}/gi).map((p) => {
      const c = parseInt(p, 16) / 255;
      return c <= 0.04045 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
    });
    const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
    const m = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
    const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
    const x = 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s;
    const y = 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s;
    return { h: Math.round((Math.atan2(y, x) * 180 / Math.PI + 360) % 360), c: Math.hypot(x, y) };
  }

  const ok = (L, C, H, A = 1) => `oklch(${L} ${C.toFixed(3)} ${H} / ${A})`;

  const clamp = (v, low, high) => Math.min(high, Math.max(low, v));

  // Without a cover, stand in swatches made from the three track colors.
  function swatchesFrom(track) {
    const one = hueOf(track.primary);
    const two = hueOf(track.secondary);
    const three = hueOf(track.tertiary || track.secondary);
    return [[0.2, Math.min(one.c, 0.07), one.h, 0.7], [0.75, two.c, two.h, 0.2], [0.72, three.c, three.h, 0.1]];
  }

  // Every color used on a page comes from the cover. Its biggest color becomes
  // the background (and decides light or dark), and the colors that stand out
  // from it become buttons, links and art. Only lightness is ever nudged, so
  // that text stays readable.
  // `mode` is set for web pages: true for a site that is dark, false for a light
  // one. A page is never flipped, so anything left in the site's own colors
  // (highlights, late text) still reads.
  function theme(track, sceneId, mode) {
    const scene = SCENES[sceneId] || SCENES.midnight;
    const all = (track.swatches?.length ? track.swatches : swatchesFrom(track))
      .map(([L, C, H, share]) => ({ L, C, H, share, x: C * Math.cos(H * Math.PI / 180), y: C * Math.sin(H * Math.PI / 180) }));
    const base = all.reduce((best, s) => (s.share * (1 + 2 * s.C) > best.share * (1 + 2 * best.C) ? s : best));
    const stand = (s) => Math.hypot(s.L - base.L, (s.x - base.x) * 2, (s.y - base.y) * 2) * s.share ** 0.3 * (1 + 5 * s.C);
    // One accent for each different hue on the cover, so a smaller color such
    // as green grass or a red shoe is not lost among shades of the main one.
    const apartHue = (s, t) => Math.abs(((s.H - t.H + 540) % 360) - 180);
    const families = [];
    for (const s of all.filter((s) => s.C >= 0.045 && s.L > 0.2).sort((x, y) => y.share * y.C - x.share * x.C)) {
      const family = families.find((f) => apartHue(f[0], s) < 24);
      if (family) family.push(s); else families.push([s]);
    }
    const weight = (f) => f.reduce((sum, s) => sum + s.share, 0);
    const picks = families
      .filter((f) => weight(f) >= 0.004)
      .sort((f, g) => weight(g) ** 0.5 * g[0].C - weight(f) ** 0.5 * f[0].C)
      .map((f) => f.reduce((x, y) => (stand(y) > stand(x) ? y : x)))
      .filter((s) => s !== base);
    // Covers with few hues fill the rest with their other tones.
    const others = all.filter((s) => s !== base && s.share >= 0.012 && !picks.includes(s)).sort((x, y) => stand(y) - stand(x));
    const ranked = [...picks, ...others];
    const one = ranked[0] || { ...base, L: base.L > 0.5 ? base.L - 0.4 : base.L + 0.4 };
    const two = ranked[1] || one;
    const three = ranked[2] || base;
    const lightest = all.reduce((x, y) => (y.L > x.L ? y : x));
    const darkest = all.reduce((x, y) => (y.L < x.L ? y : x));

    const dark = mode ?? base.L < 0.62;
    const flipped = dark !== (base.L < 0.62);
    let bgL = dark ? clamp(base.L, 0.12, 0.48) : clamp(base.L, 0.72, 0.95);
    if (mode !== undefined) bgL = dark ? clamp(base.L, 0.14, 0.26) : clamp(base.L, 0.86, 0.95);
    // Turned the other way, the background takes the cover's most telling hue.
    const ground = flipped && base.C < 0.04 ? one : base;
    const bgC = Math.min(ground.C, flipped ? 0.07 : 0.25);
    const bright = dark && bgL > 0.36; // A strong mid tone needs paler text.
    const deeper = !dark && bgL < 0.82;
    const panelL = dark ? bgL + (bright ? -0.05 : 0.05) : Math.min(0.975, bgL + 0.08);
    // A color as it is on the cover, moved only if it would vanish into the page.
    const apart = (s, gap) => (Math.abs(s.L - panelL) >= gap ? s.L : dark ? panelL + gap : panelL - gap);
    const exact = (s, L = s.L, A = 1) => ok(+L.toFixed(3), Math.min(s.C, 0.3), s.H, A);
    const tint = (L, s, most, A = 1) => ok(+L.toFixed(3), Math.min(s.C, most), s.H, A);
    const btnL = apart(one, 0.2);

    // The same song always gets the same layout, and no two songs share one.
    const seed = track.title ? hash(`${track.title}|${track.artist || ''}`) % 1000000 : 0;
    const vary = seeded(seed);
    return {
      dark, font: scene.font, scene: sceneId, seed,
      words: wordObjects(`${track.title || ''} ${track.artist || ''}`),
      speed: .7 + vary() * .7, amount: .7 + vary() * .6, height: .8 + vary() * .45,
      count: Math.floor(vary() * 5), heroX: vary(), heroY: vary(),
      a: ground.H, b: one.H, chroma: bgC, accent: Math.min(one.C, 0.17),
      bg: tint(bgL, ground, bgC),
      // Chrome's own bars are lettered in white, so a pale cover is deepened
      // just far enough for that. Darker covers use the page color exactly.
      chromeL: dark ? bgL : 0.56,
      sky: tint(bgL + (dark ? 0.06 : 0.03), one, Math.max(bgC, 0.09)),
      panel: tint(panelL, ground, Math.min(bgC, dark ? 0.17 : 0.1), 0.94),
      bar: tint(panelL, ground, Math.min(bgC, dark ? 0.17 : 0.1), 0.97),
      card: tint(dark ? bgL + 0.1 : bgL + 0.035, ground, Math.min(bgC, dark ? 0.12 : 0.08), 0.95),
      field: tint(dark ? bgL - 0.02 : 0.99, ground, 0.04),
      text: tint(dark ? 0.96 : 0.21, base, dark ? 0.025 : 0.06),
      muted: tint(bright ? 0.93 : dark ? 0.84 : deeper ? 0.3 : 0.37, base, 0.05),
      line: tint(dark ? bgL + 0.27 : bgL - 0.2, one, 0.12),
      link: tint(bright ? 0.93 : dark ? 0.87 : deeper ? 0.33 : 0.41, one, 0.16),
      link2: tint(bright ? 0.92 : dark ? 0.84 : deeper ? 0.31 : 0.39, two, 0.15),
      head: tint(bright ? 0.97 : dark ? 0.93 : 0.29, one, 0.13),
      btn: exact(one, btnL),
      btnText: ok(btnL > 0.62 ? 0.17 : 0.98, Math.min(one.C, 0.03), one.H),
      deep: tint(dark ? Math.min(bgL * 0.6, 0.14) : clamp(darkest.L, 0.18, 0.37), darkest, 0.12),
      mid: exact(two, apart(two, 0.14)),
      pop: exact(one, btnL),
      pop2: exact(two, apart(two, 0.2)),
      soft: exact(lightest, Math.max(lightest.L, 0.86)),
      hud: [one, two, three].map((s) => exact(s, clamp(s.L, 0.7, 0.9)))
    };
  }

  // ----------------------------------------------------------- the song

  // Words in the title or artist put those very things into the scene.
  const WORDS = [
    [/love|heart|valentine|crush/, 'heart'], [/moon|lunar/, 'moon'], [/star/, 'star'], [/sun|solar|summer/, 'sun'],
    [/rain|storm/, 'umbrella'], [/cloud|sky|heaven/, 'cloud'], [/ocean|sea\b|wave|sail|boat|ship/, 'boat'],
    [/fish|swim|water/, 'fish'], [/island|palm|tropic|beach/, 'palm'], [/bird|fly|wing|dove/, 'bird'],
    [/butterfl/, 'butterfly'], [/flower|rose|bloom|daisy|lily/, 'flower'], [/leaf|leaves|autumn|fall\b|tree/, 'leaf'],
    [/fire|burn|flame/, 'flame'], [/snow|winter|frozen|cold|ice\b/, 'snowflake'], [/christmas|december/, 'snowman'],
    [/car\b|drive|road|ride/, 'car'], [/rocket|space|mars|astro/, 'rocket'], [/alien|ufo/, 'saucer'],
    [/planet|world|saturn|orbit/, 'planet'], [/dance|disco|party|club/, 'disco'], [/electric|power|shock|thunder|volt/, 'bolt'],
    [/sugar|candy|sweet|honey/, 'lollipop'], [/ice ?cream|vanilla/, 'icecream'], [/diamond|gold|jewel|crystal|pearl/, 'gem'],
    [/bed\b|sleep|dream|pillow|peace/, 'pillow'], [/tired|sleep|night night/, 'zzz'], [/song|music|melody|sing/, 'note'],
    [/radio|tape|mixtape/, 'cassette'], [/record|vinyl/, 'vinyl'], [/hear|listen|sound/, 'headphones'],
    [/letter|write|message|call/, 'letter'], [/balloon|birthday/, 'balloon'], [/home|house|cabin/, 'cabin'],
    [/light|lamp|city|street/, 'lamp'], [/shell|sand|shore/, 'shell'], [/jelly/, 'jelly']
  ];
  const wordObjects = (text) => WORDS.filter(([test]) => test.test(text.toLowerCase())).map(([, name]) => name).slice(0, 3);

  // The album cover of the current song, as a small bitmap.
  let cover = null;
  let coverKey = '';
  async function setCover(thumb) {
    if (thumb === coverKey) return false;
    coverKey = thumb || '';
    cover = null;
    if (!thumb) return false;
    const bytes = Uint8Array.from(atob(thumb.split(',')[1]), (ch) => ch.charCodeAt(0));
    const bitmap = await createImageBitmap(new Blob([bytes], { type: 'image/jpeg' }));
    if (coverKey !== thumb) return false;
    cover = bitmap;
    return true;
  }

  // A piece of the cover cut into a shape, at x, y with radius s.
  function coverPiece(c, x, y, s, p, shape, turn, crop, alpha) {
    if (!cover) return;
    c.save();
    c.translate(x, y); c.rotate(turn); c.globalAlpha *= alpha;
    const outline = new Path2D();
    if (shape === 'heart') outline.addPath(new Path2D(HEART), new DOMMatrix().scale(s, s));
    else if (shape === 'diamond') outline.addPath(new Path2D('M0-1.15L1 0L0 1.15L-1 0Z'), new DOMMatrix().scale(s, s));
    else if (shape === 'tile') outline.roundRect(-s * .85, -s * .85, s * 1.7, s * 1.7, s * .25);
    else outline.arc(0, 0, s, 0, TAU);
    c.lineWidth = Math.max(2, s * .09); c.strokeStyle = p.soft; c.stroke(outline);
    c.clip(outline);
    const side = cover.width * crop[2];
    c.drawImage(cover, crop[0] * (cover.width - side), crop[1] * (cover.height - side), side, side, -s * 1.15, -s * 1.15, s * 2.3, s * 2.3);
    c.restore();
  }

  const SHAPES = { love: 'heart', city: 'tile', fire: 'diamond', neon: 'diamond' };

  // Drifting cut-outs, each showing a different part of the cover.
  function coverPieces(c, W, H, t, p, size, gutter, alpha) {
    const r = seeded(p.seed + 5);
    const count = 4 + (p.seed % 3);
    for (let i = 0; i < count; i++) {
      const side = (i + p.seed) % 2;
      const x = (side ? .985 - r() * gutter : .015 + r() * gutter) * W + Math.sin(t * .3 * p.speed + i) * 8;
      const y = H * .16 + ((i + r()) / count) * H * .64 + Math.sin(t * .5 * p.speed + i * 2) * 9;
      const shape = r() > .4 ? (SHAPES[p.scene] || 'circle') : 'circle';
      coverPiece(c, x, y, size * (.6 + r() * .7), p, shape, Math.sin(t * .3 + i) * .18, [r(), r(), .3 + r() * .35], alpha);
    }
  }

  // The whole cover, enlarged and softened into the sky. 'soft-light' tints
  // without changing how light the sky is much, so text stays readable.
  function coverSky(c, W, H, t, p, alpha) {
    if (!cover) return;
    const size = Math.max(W, H) * 1.3;
    c.save();
    c.globalAlpha = alpha; c.globalCompositeOperation = 'soft-light'; c.filter = 'blur(14px)';
    c.translate(W * (.3 + p.heroX * .4), H * .5); c.rotate(Math.sin(t * .04 * p.speed) * .25);
    c.drawImage(cover, -size / 2, -size / 2, size, size);
    c.restore();
  }

  // ---------------------------------------------------------------- shapes
  // Every object is drawn inside a box from -1 to 1.

  const path = (c, d, fill) => { c.fillStyle = fill; c.fill(new Path2D(d)); };
  const line = (c, d, color, w) => {
    c.strokeStyle = color; c.lineWidth = w; c.lineCap = c.lineJoin = 'round'; c.stroke(new Path2D(d));
  };
  const dot = (c, x, y, r, fill) => { c.fillStyle = fill; c.beginPath(); c.arc(x, y, r, 0, TAU); c.fill(); };
  const oval = (c, x, y, rx, ry, turn, fill) => {
    c.fillStyle = fill; c.beginPath(); c.ellipse(x, y, rx, ry, turn, 0, TAU); c.fill();
  };
  const glow = (c, x, y, r, color) => {
    const g = c.createRadialGradient(x, y, 0, x, y, r);
    g.addColorStop(0, color); g.addColorStop(1, 'transparent');
    c.fillStyle = g; c.fillRect(x - r, y - r, r * 2, r * 2);
  };
  const HEART = 'M0 .8C-1.5-.2-.8-1.15 0-.4C.8-1.15 1.5-.2 0 .8Z';

  const OBJECTS = {
    star(c, p) {
      glow(c, 0, 0, 1, p.pop);
      path(c, 'M0-1Q.12-.12 1 0Q.12.12 0 1Q-.12.12-1 0Q-.12-.12 0-1Z', p.soft);
    },
    moon(c, p) {
      glow(c, 0, 0, 1, p.mid);
      path(c, 'M.2-.62A.65.65 0 1 0 .62.3A.5.5 0 0 1 .2-.62Z', p.soft);
      dot(c, -.25, .2, .08, p.pop); dot(c, -.05, -.2, .05, p.pop);
    },
    planet(c, p) {
      dot(c, 0, 0, .55, p.pop2);
      dot(c, -.18, -.18, .2, p.soft); dot(c, .2, .18, .1, p.mid);
      c.save(); c.rotate(-.35); c.scale(1, .3);
      c.strokeStyle = p.pop; c.lineWidth = .16; c.beginPath(); c.arc(0, 0, .92, -.25, Math.PI + .25); c.stroke();
      c.restore();
    },
    rocket(c, p) {
      path(c, 'M-.16.55Q0 1.05.16.55Z', p.pop);
      path(c, 'M0-1C.5-.55.45.15.3.55H-.3C-.45.15-.5-.55 0-1Z', p.soft);
      path(c, 'M-.33.1L-.66.7L-.29.55ZM.33.1L.66.7L.29.55Z', p.pop2);
      dot(c, 0, -.3, .2, p.pop2); dot(c, 0, -.3, .11, p.deep);
    },
    saucer(c, p) {
      oval(c, 0, -.14, .42, .38, 0, p.pop);
      oval(c, 0, .08, .95, .27, 0, p.soft);
      for (const x of [-.55, -.18, .18, .55]) dot(c, x, .1, .07, p.pop2);
    },
    cloud(c, p) {
      for (const [x, y, r] of [[-.5, .1, .32], [-.1, -.14, .48], [.36, .02, .38], [.66, .18, .24]]) dot(c, x, y, r, p.soft);
      path(c, 'M-.8.12H.9V.42H-.8Z', p.soft);
    },
    bird(c, p) {
      line(c, 'M-.9-.1Q-.45-.55 0 .05Q.45-.55.9-.1', p.deep, .13);
    },
    balloon(c, p) {
      line(c, 'M0 .2Q.18.5 0 .65T.05 1', p.deep, .04);
      oval(c, 0, -.35, .52, .62, 0, p.pop);
      path(c, 'M-.1.25L.1.25L0 .12Z', p.pop);
      oval(c, -.2, -.6, .1, .18, .5, p.soft);
    },
    hotair(c, p) {
      path(c, 'M0-1C.95-1 .85 0 .22.45H-.22C-.85 0-.95-1 0-1Z', p.pop);
      path(c, 'M0-1C.4-1 .4 0 .09.45H-.09C-.4 0-.4-1 0-1Z', p.soft);
      line(c, 'M-.2.45L-.14.7M.2.45L.14.7', p.deep, .05);
      path(c, 'M-.18.68H.18L.14 1H-.14Z', p.deep);
    },
    heart(c, p) { path(c, HEART, p.pop); oval(c, -.42, -.3, .14, .22, .8, p.soft); },
    letter(c, p) {
      path(c, 'M-.85-.55H.85V.55H-.85Z', p.soft);
      line(c, 'M-.85-.55L0 .12L.85-.55', p.mid, .08);
      c.save(); c.translate(0, .1); c.scale(.26, .26); path(c, HEART, p.pop); c.restore();
    },
    flower(c, p) {
      for (let i = 0; i < 6; i++) {
        const a = i * TAU / 6;
        oval(c, Math.cos(a) * .48, Math.sin(a) * .48, .42, .27, a, i % 2 ? p.pop : p.pop2);
      }
      dot(c, 0, 0, .28, p.soft); dot(c, 0, 0, .13, p.pop);
    },
    leaf(c, p) {
      path(c, 'M-.8.8C-.9-.3 0-.9.85-.85C.9.2.2.95-.8.8Z', p.mid);
      line(c, 'M-.85.85L.45-.45', p.soft, .07);
    },
    butterfly(c, p, t) {
      c.scale(.45 + .55 * Math.abs(Math.sin(t * 6)), 1);
      path(c, 'M0 0C.3-1 1.1-.85.9-.25C.8 0 .5 0 0 0C.5.05.85.3.65.65C.4 1 .1.5 0 0Z', p.pop);
      path(c, 'M0 0C-.3-1-1.1-.85-.9-.25C-.8 0-.5 0 0 0C-.5.05-.85.3-.65.65C-.4 1-.1.5 0 0Z', p.pop);
      dot(c, .5, -.4, .14, p.soft); dot(c, -.5, -.4, .14, p.soft);
      line(c, 'M0-.35V.45', p.deep, .14);
    },
    boat(c, p) {
      line(c, 'M0 .4V-.95', p.deep, .07);
      path(c, 'M.06-.9L.75.25H.06Z', p.soft);
      path(c, 'M-.08-.65L-.62.25H-.08Z', p.pop2);
      path(c, 'M-.9.4H.9L.6.8H-.6Z', p.pop);
    },
    fish(c, p) {
      oval(c, -.1, 0, .66, .4, 0, p.pop);
      path(c, 'M.45 0L.95-.4V.4Z', p.pop);
      path(c, 'M-.2-.36Q.1-.75.3-.3Z', p.pop2);
      dot(c, -.45, -.08, .1, p.soft); dot(c, -.47, -.08, .05, p.deep);
    },
    jelly(c, p, t) {
      for (let i = -2; i <= 2; i++) {
        const x = i * .22, s = Math.sin(t * 2 + i) * .12;
        line(c, `M${x} 0Q${x + s} .4 ${x} .65T${x + s} 1`, p.pop2, .07);
      }
      path(c, 'M-.7.05C-.7-1.15.7-1.15.7.05Q.35-.15 0 .05Q-.35-.15-.7.05Z', p.pop);
      dot(c, -.26, -.45, .12, p.soft);
    },
    shell(c, p) {
      path(c, 'M0 .7L-.85-.1C-.75-.85.75-.85.85-.1Z', p.pop2);
      for (const x of [-.55, -.2, .2, .55]) line(c, `M0 .65L${x} -.45`, p.soft, .07);
    },
    umbrella(c, p) {
      line(c, 'M0-.2V.7Q0 .95-.25.82', p.deep, .09);
      path(c, 'M-.95 0C-.85-1.25.85-1.25.95 0Q.63-.28.32 0Q0-.28-.32 0Q-.63-.28-.95 0Z', p.pop);
    },
    lighthouse(c, p, t) {
      c.save(); c.globalAlpha *= .3;
      const s = Math.sin(t * .8) * .35;
      path(c, `M0-.62L-1.6 ${-.95 + s}V${-.3 + s}ZM0-.62L1.6 ${-.95 - s}V${-.3 - s}Z`, p.soft); c.restore();
      path(c, 'M-.3 1L-.18-.45H.18L.3 1Z', p.soft);
      path(c, 'M-.26.55L-.23.2H.23L.26.55Z', p.pop);
      path(c, 'M-.24-.45H.24V-.75H-.24ZM-.28-.75L0-1L.28-.75Z', p.deep);
      dot(c, 0, -.6, .11, p.pop2);
    },
    palm(c, p) {
      line(c, 'M.1 1Q-.15.3.05-.35', p.deep, .14);
      for (const d of ['M.05-.35Q-.5-.95-1-.35Q-.5-.6.05-.35', 'M.05-.35Q.6-.95 1-.2Q.6-.55.05-.35',
        'M.05-.35Q-.35-.9-.35-1Q.1-.85.05-.35', 'M.05-.35Q-.6-.35-.8.2Q-.45-.2.05-.35',
        'M.05-.35Q.6-.35.75.25Q.45-.2.05-.35']) { path(c, d, p.mid); line(c, d, p.mid, .09); }
      dot(c, -.08, -.28, .11, p.pop); dot(c, .17, -.25, .11, p.pop);
    },
    sun(c, p, t) {
      glow(c, 0, 0, 1, p.pop2);
      c.save(); c.rotate(t * .15);
      for (let i = 0; i < 12; i++) { c.rotate(TAU / 12); line(c, 'M0-.6V-.88', p.pop2, .08); }
      c.restore(); dot(c, 0, 0, .46, p.pop2); dot(c, -.14, -.14, .14, p.soft);
    },
    icecream(c, p) {
      path(c, 'M-.38 0L0 1L.38 0Z', p.pop2);
      dot(c, 0, -.2, .45, p.pop); dot(c, 0, -.62, .32, p.soft); dot(c, .05, -.92, .1, p.pop2);
    },
    car(c, p) {
      glow(c, .95, .15, .7, p.soft);
      path(c, 'M-.95.3V0Q-.7-.05-.5-.4H.25Q.5-.05.95.05V.3Z', p.pop);
      path(c, 'M-.38-.3H-.1V-.02H-.55ZM0-.3H.2L.4-.02H0Z', p.soft);
      for (const x of [-.55, .55]) { dot(c, x, .32, .2, p.deep); dot(c, x, .32, .08, p.soft); }
    },
    lamp(c, p) {
      glow(c, .28, -.6, .65, p.pop2);
      line(c, 'M-.1 1V-.55Q-.1-.85.28-.8', p.deep, .1);
      path(c, 'M.1-.76H.46L.4-.55H.16Z', p.soft);
    },
    bolt(c, p) {
      glow(c, 0, 0, 1, p.pop2);
      const d = 'M.2-1L-.55.12H-.05L-.3 1L.6-.22H.05Z';
      path(c, d, p.pop); line(c, d, p.soft, .07);
    },
    lollipop(c, p, t) {
      line(c, 'M0 .2V1', p.soft, .12);
      dot(c, 0, -.3, .62, p.pop);
      c.save(); c.translate(0, -.3); c.rotate(t * .6);
      c.strokeStyle = p.soft; c.lineWidth = .13; c.lineCap = 'round'; c.beginPath();
      for (let a = 0; a < TAU * 2.2; a += .2) c.lineTo(Math.cos(a) * a * .042, Math.sin(a) * a * .042);
      c.stroke(); c.restore();
    },
    disco(c, p, t) {
      line(c, 'M0-1V-.6', p.soft, .05);
      dot(c, 0, 0, .66, p.mid);
      c.save(); c.beginPath(); c.arc(0, 0, .66, 0, TAU); c.clip();
      for (let y = -.66; y < .66; y += .18) for (let x = -.66; x < .66; x += .18) {
        if (Math.sin(x * 31 + y * 17 + t * 3) > .35) { c.fillStyle = p.soft; c.fillRect(x, y, .15, .15); }
        else if (Math.sin(x * 13 - y * 29 + t * 2) > .5) { c.fillStyle = p.pop; c.fillRect(x, y, .15, .15); }
      }
      c.restore();
    },
    note(c, p) {
      oval(c, -.4, .55, .3, .22, -.3, p.pop); oval(c, .5, .35, .3, .22, -.3, p.pop);
      line(c, 'M-.13.5V-.65L.77-.85V.3', p.pop, .12);
    },
    vinyl(c, p, t) {
      dot(c, 0, 0, .92, p.deep);
      c.strokeStyle = p.mid; c.lineWidth = .025;
      for (const r of [.55, .68, .8]) { c.beginPath(); c.arc(0, 0, r, 0, TAU); c.stroke(); }
      c.rotate(t * 1.4); dot(c, 0, 0, .36, p.pop); dot(c, .17, 0, .08, p.soft); dot(c, 0, 0, .06, p.deep);
    },
    headphones(c, p) {
      line(c, 'M-.72.25C-.85-1.05.85-1.05.72.25', p.pop2, .17);
      oval(c, -.68, .38, .24, .42, .1, p.pop); oval(c, .68, .38, .24, .42, -.1, p.pop);
    },
    cassette(c, p, t) {
      path(c, 'M-.95-.6H.95V.6H-.95Z', p.pop);
      path(c, 'M-.75-.45H.75V.1H-.75Z', p.soft);
      for (const x of [-.36, .36]) {
        dot(c, x, -.17, .18, p.deep);
        c.save(); c.translate(x, -.17); c.rotate(t * 3); line(c, 'M-.11 0H.11M0-.11V.11', p.soft, .05); c.restore();
      }
      path(c, 'M-.45.6L-.32.25H.32L.45.6Z', p.pop2);
    },
    snowflake(c, p) {
      for (let i = 0; i < 6; i++) { c.rotate(TAU / 6); line(c, 'M0 0V-.9M0-.55L-.24-.78M0-.55L.24-.78', p.soft, .09); }
    },
    snowman(c, p) {
      dot(c, 0, .55, .45, p.soft); dot(c, 0, -.08, .32, p.soft); dot(c, 0, -.55, .23, p.soft);
      path(c, 'M-.24-.72H.24V-.78H.14V-1H-.14V-.78H-.24Z', p.deep);
      path(c, 'M-.3-.36H.3V-.24H-.3ZM.14-.3L.32.14H.18Z', p.pop);
      dot(c, -.08, -.6, .035, p.deep); dot(c, .08, -.6, .035, p.deep);
      path(c, 'M0-.55L.24-.5L0-.47Z', p.pop2);
    },
    lantern(c, p, t) {
      glow(c, 0, 0, 1, p.pop2);
      path(c, 'M-.34-.5Q-.6 0-.34.5H.34Q.6 0 .34-.5Z', p.pop);
      path(c, 'M-.3-.62H.3V-.48H-.3ZM-.3.48H.3V.62H-.3Z', p.deep);
      dot(c, 0, .05, .15 + Math.sin(t * 7) * .02, p.soft);
    },
    flame(c, p, t) {
      const s = Math.sin(t * 7) * .1;
      path(c, `M0 1C-.9.9-.75 0-.15-.35Q-.2.1.1.15Q-.1-.55 ${s} -1C.3-.4.9 0 .65.55Q.5.95 0 1Z`, p.pop);
      path(c, 'M0 .95C-.45.9-.3.4.02.15C.1.45.45.5.32.75Q.22.93 0 .95Z', p.soft);
    },
    gem(c, p) {
      glow(c, 0, 0, 1, p.mid);
      path(c, 'M-.4-.55H.4L.75-.15L0 .75L-.75-.15Z', p.pop);
      line(c, 'M-.75-.15H.75M-.4-.55L-.22-.15L0 .75L.22-.15L.4-.55', p.soft, .05);
    },
    pillow(c, p) {
      path(c, 'M-.85-.45Q0-.25.85-.45Q.65 0 .85.45Q0 .25-.85.45Q-.65 0-.85-.45Z', p.soft);
      line(c, 'M-.5-.05Q0 .15.5-.05', p.mid, .06);
    },
    zzz(c, p) {
      line(c, 'M-.75.3H-.25L-.75.85H-.25M-.1-.2H.35L-.1.3H.35M.42-.8H.85L.42-.3H.85', p.deep, .12);
    },
    cabin(c, p) {
      glow(c, 0, .35, .8, p.pop2);
      path(c, 'M-.6 1V.15L0-.45L.6.15V1ZM.25-.2V-.55H.45V.0Z', p.deep);
      path(c, 'M-.16.3H.16V.62H-.16Z', p.pop2);
    },
    pine(c, p) {
      for (let i = 0; i < 4; i++) {
        const y = -1 + i * .38, w = .25 + i * .17;
        path(c, `M0 ${y}L${w} ${y + .62}H${-w}Z`, p.deep);
      }
      path(c, 'M-.08.7H.08V1H-.08Z', p.deep);
    }
  };

  function drawObject(c, name, x, y, size, p, t = 0, turn = 0, alpha = 1) {
    c.save();
    c.translate(x, y); c.rotate(turn); c.scale(size, size); c.globalAlpha *= alpha;
    OBJECTS[name](c, p, t);
    c.restore();
  }

  // ---------------------------------------------------------------- scenes
  // hero: the big object in the sky. things: what floats around. ground: what
  // runs along the bottom. fall: particles. corner: the object that sits in the
  // bottom left of web pages.

  const SERIF = '"Hoefler Text", Baskerville, Georgia, serif';
  const ROUND = '"Avenir Next", ui-rounded, sans-serif';

  const SCENES = {
    midnight: {
      name: 'Midnight', dark: true, font: SERIF, hero: 'moon', things: ['star', 'star', 'star', 'planet', 'bird'],
      ground: 'pines', fall: 'trails', corner: 'cabin',
      words: /star|night|moon|midnight|dark|shadow|owl|evening|nocturn|lunar|3 ?am|after hours/
    },
    ocean: {
      name: 'Rain and ocean', dark: false, font: '"Gill Sans", "Gill Sans MT", sans-serif', hero: 'cloud',
      things: ['cloud', 'bird', 'boat', 'umbrella', 'fish', 'shell', 'jelly'], ground: 'waves', fall: 'rain',
      corner: 'lighthouse',
      words: /rain|ocean|sea\b|water|wave|tide|river|swim|beach|harbou?r|lake|drown|storm|sail|island/
    },
    neon: {
      name: 'Neon pop', dark: true, font: 'Phosphate, Impact, sans-serif', hero: 'disco',
      things: ['bolt', 'lollipop', 'note', 'cassette', 'headphones', 'gem', 'star', 'vinyl'], ground: 'tubes',
      fall: 'confetti', corner: 'lollipop',
      words: /neon|party|dance|disco|electric|sugar|candy|pop\b|club|funk|energy|voltage|crazy|boom|freak/
    },
    love: {
      name: 'Hearts', dark: false, font: SERIF, hero: 'hotair', things: ['heart', 'balloon', 'letter', 'heart', 'flower', 'cloud'],
      ground: 'hills', fall: 'petals', corner: 'balloon',
      words: /love|heart|kiss|baby|darling|honey|valentine|crush|romance|forever|yours|amor|marry/
    },
    summer: {
      name: 'Summer', dark: false, font: ROUND, hero: 'sun', things: ['bird', 'cloud', 'icecream', 'shell', 'boat', 'balloon'],
      ground: 'dunes', fall: 'none', corner: 'palm',
      words: /summer|sun|beach|vacation|holiday|tropic|paradise|gold|yellow|july|august|mango|peach|california/
    },
    city: {
      name: 'City lights', dark: true, font: '"Avenir Next Condensed", "Helvetica Neue", sans-serif', hero: 'moon',
      things: ['star', 'saucer', 'cassette', 'headphones', 'note', 'car'], ground: 'skyline', fall: 'drizzle', corner: 'lamp',
      words: /city|street|drive|road|car\b|town|york|tokyo|london|angeles|highway|traffic|downtown|subway|ride/
    },
    garden: {
      name: 'Garden', dark: false, font: SERIF, hero: 'sun', things: ['butterfly', 'flower', 'leaf', 'bird', 'flower', 'butterfly'],
      ground: 'garden', fall: 'leaves', corner: 'flower',
      words: /flower|garden|rose|bloom|spring|green|tree|forest|leaf|leaves|field|meadow|daisy|lily|butterfl/
    },
    space: {
      name: 'Space', dark: true, font: '"Futura", "Avenir Next", sans-serif', hero: 'planet',
      things: ['rocket', 'saucer', 'star', 'planet', 'star', 'gem'], ground: 'craters', fall: 'stars', corner: 'rocket',
      words: /space|galaxy|cosmic|planet|mars|rocket|astro|orbit|universe|alien|gravity|nova|satellite|saturn|sky\b/
    },
    fire: {
      name: 'Fire', dark: true, font: 'Copperplate, "Avenir Next", serif', hero: 'sun', things: ['flame', 'lantern', 'flame', 'gem', 'bolt'],
      ground: 'flames', fall: 'embers', corner: 'lantern',
      words: /fire|burn|flame|heat|hot\b|hell|devil|smoke|ash|blaze|rage|lava|phoenix/
    },
    winter: {
      name: 'Winter', dark: false, font: SERIF, hero: 'moon', things: ['snowflake', 'snowflake', 'cloud', 'bird', 'lantern'],
      ground: 'snow', fall: 'snow', corner: 'snowman',
      words: /snow|winter|cold|ice\b|frozen|freeze|christmas|december|january|frost|blizzard|polar/
    },
    dream: {
      name: 'Daydream', dark: false, font: ROUND, hero: 'moon', things: ['cloud', 'pillow', 'zzz', 'balloon', 'star', 'butterfly', 'hotair'],
      ground: 'clouds', fall: 'bubbles', corner: 'balloon',
      words: /dream|sleep|bed\b|peace|cloud|calm|slow|soft|lullaby|quiet|float|heaven|angel|lazy|chill|morning/
    }
  };

  // Words in the title decide. Otherwise the cover's color picks a fitting mood.
  function pickScene(track) {
    const text = `${track.title} ${track.artist || ''}`.toLowerCase();
    const title = track.title.toLowerCase();
    for (const source of [title, text]) {
      const found = Object.keys(SCENES).find((id) => SCENES[id].words.test(source));
      if (found) return found;
    }
    const { h, c } = hueOf(track.primary || '#888888');
    const pool = c < 0.05 ? ['midnight', 'city', 'winter']
      : h < 50 || h >= 340 ? ['love', 'fire', 'neon']
      : h < 115 ? ['summer', 'fire', 'dream']
      : h < 185 ? ['garden', 'dream']
      : h < 250 ? ['ocean', 'winter', 'city']
      : h < 300 ? ['midnight', 'space', 'city']
      : ['neon', 'love', 'space'];
    return pool[hash(text) % pool.length];
  }

  // ---------------------------------------------------------------- ground

  function ridge(c, W, H, base, amp, fill, seed, step = 10) {
    const r = seeded(seed), a = r() * 9, b = r() * 9;
    c.fillStyle = fill; c.beginPath(); c.moveTo(0, H);
    for (let x = 0; x <= W + step; x += step) {
      c.lineTo(x, H - base - (Math.sin(x / 170 + a) + Math.sin(x / 67 + b) * .4) * amp);
    }
    c.lineTo(W, H); c.fill();
  }

  // gh is the height of the ground band in pixels.
  const GROUND = {
    pines(c, W, H, gh, p) {
      ridge(c, W, H, gh * .34, gh * .1, p.deep, 4 + p.seed);
      const r = seeded(8 + p.seed);
      for (let x = 0; x < W; x += gh * .2 + r() * gh * .22) {
        const s = gh * (.16 + r() * .3);
        drawObject(c, 'pine', x, H - gh * .3 - s * .6, s, p);
      }
    },
    waves(c, W, H, gh, p, t) {
      c.save();
      const base = c.globalAlpha;
      [p.mid, p.pop2, p.deep].forEach((color, k) => {
        c.fillStyle = color; c.globalAlpha = base * (k === 1 ? .55 : .9); c.beginPath(); c.moveTo(0, H);
        for (let x = 0; x <= W + 10; x += 10) {
          c.lineTo(x, H - gh * (.62 - k * .2) + Math.sin(x / (90 + k * 30) + t * (.8 + k * .3) + k * 2) * gh * .09);
        }
        c.lineTo(W, H); c.fill();
      });
      c.restore();
      drawObject(c, 'boat', (t * 14) % (W + 200) - 100, H - gh * .7 + Math.sin(t * 1.4) * 3, gh * .24, p, t, Math.sin(t * 1.4) * .08);
    },
    tubes(c, W, H, gh, p, t) {
      const n = Math.max(24, Math.floor(W / 30));
      c.save();
      const base = c.globalAlpha;
      c.lineCap = 'round';
      for (let i = 0; i < n; i++) {
        const x = (i + .5) * W / n;
        const v = .35 + .3 * Math.sin(t * (2.3 + (i * 7 % 5) * .6) + i * 1.7) + .2 * Math.sin(t * 5 + i * 2.9);
        const top = H - Math.max(.08, v) * gh;
        for (const [w, a, color] of [[14, .2, 0], [7, .55, 0], [2, 1, 1]]) {
          c.globalAlpha = base * a; c.lineWidth = w; c.strokeStyle = color ? p.soft : (i % 2 ? p.pop : p.pop2);
          c.beginPath(); c.moveTo(x, H + 8); c.lineTo(x, top); c.stroke();
        }
      }
      c.restore();
    },
    hills(c, W, H, gh, p) {
      ridge(c, W, H, gh * .5, gh * .13, p.pop2, 11 + p.seed);
      ridge(c, W, H, gh * .3, gh * .1, p.pop, 12 + p.seed);
      const r = seeded(6 + p.seed);
      for (let x = 30; x < W; x += 70 + r() * 90) drawObject(c, 'heart', x, H - gh * (.12 + r() * .2), gh * .08, { ...p, pop: p.soft });
    },
    dunes(c, W, H, gh, p, t) {
      ridge(c, W, H, gh * .5, gh * .1, p.mid, 21 + p.seed);
      ridge(c, W, H, gh * .28, gh * .09, p.pop2, 22 + p.seed);
      const r = seeded(23 + p.seed);
      for (let x = 90; x < W; x += 260 + r() * 240) {
        drawObject(c, 'palm', x, H - gh * .55, gh * (.3 + r() * .2), p, t, Math.sin(t + x) * .03);
      }
    },
    skyline(c, W, H, gh, p, t) {
      for (const [seed, scale, color] of [[31, 1, p.mid], [32, .68, p.deep]]) {
        const r = seeded(seed + p.seed);
        for (let x = -10; x < W;) {
          const w = 34 + r() * 60, h = gh * scale * (.35 + r() * .65);
          c.fillStyle = color; c.fillRect(x, H - h, w, h);
          if (scale < 1) for (let wy = H - h + 8; wy < H - 8; wy += 12) for (let wx = x + 6; wx < x + w - 8; wx += 11) {
            if (r() > .6 && Math.sin(t * .7 + wx + wy) > -.7) { c.fillStyle = r() > .5 ? p.pop : p.soft; c.fillRect(wx, wy, 4, 5); }
          }
          x += w + 3;
        }
      }
      drawObject(c, 'car', (t * 70) % (W + 260) - 130, H - gh * .1, gh * .2, p, t);
    },
    garden(c, W, H, gh, p, t) {
      ridge(c, W, H, gh * .22, gh * .07, p.mid, 41 + p.seed);
      const r = seeded(42 + p.seed);
      for (let x = 10; x < W; x += 24 + r() * 46) {
        const h = gh * (.22 + r() * .42), sway = Math.sin(t * 1.2 + x) * 4;
        c.strokeStyle = p.deep; c.lineWidth = 3; c.beginPath();
        c.moveTo(x, H); c.quadraticCurveTo(x - sway, H - h / 2, x + sway, H - h); c.stroke();
        drawObject(c, r() > .25 ? 'flower' : 'leaf', x + sway, H - h, gh * (.08 + r() * .08), p, t, sway * .03);
      }
    },
    craters(c, W, H, gh, p) {
      ridge(c, W, H, gh * .4, gh * .08, p.mid, 51 + p.seed);
      const r = seeded(52 + p.seed);
      for (let x = 20; x < W; x += 60 + r() * 130) oval(c, x, H - gh * (.06 + r() * .2), gh * (.07 + r() * .12), gh * .04, 0, p.deep);
    },
    flames(c, W, H, gh, p, t) {
      const r = seeded(61 + p.seed);
      for (let x = 0; x < W + 40; x += 22 + r() * 26) {
        const s = gh * (.22 + r() * .34);
        drawObject(c, 'flame', x, H - s * .75, s, p, t + x, Math.sin(t * 3 + x) * .06, .92);
      }
    },
    snow(c, W, H, gh, p, t) {
      ridge(c, W, H, gh * .42, gh * .1, p.soft, 71 + p.seed);
      const r = seeded(72 + p.seed);
      for (let x = 40; x < W; x += 90 + r() * 180) {
        drawObject(c, r() > .25 ? 'pine' : 'snowman', x, H - gh * .58, gh * (.2 + r() * .18), { ...p, deep: p.mid }, t);
      }
      ridge(c, W, H, gh * .18, gh * .07, p.soft, 73 + p.seed);
    },
    clouds(c, W, H, gh, p, t) {
      const r = seeded(81 + p.seed);
      for (const [alpha, lift, color] of [[.75, .42, p.pop2], [1, .12, p.soft]]) {
        for (let x = -40; x < W + 60; x += gh * .45 + r() * gh * .25) {
          drawObject(c, 'cloud', x + Math.sin(t * .3 + x) * 8, H - gh * lift + r() * gh * .12, gh * (.34 + r() * .2), { ...p, soft: color }, t, 0, alpha);
        }
      }
    }
  };

  // ---------------------------------------------------------------- falling

  const drops = (() => { const r = seeded(91); return Array.from({ length: 220 }, () => [r(), r(), .5 + r(), r()]); })();

  function fall(c, kind, W, H, t, p, amount) {
    if (kind === 'none') return;
    const count = Math.min(drops.length, Math.round(drops.length * amount * p.amount * Math.min(1, W * H / 900000)));
    c.lineCap = 'round';
    for (let i = 0; i < count; i++) {
      const [dx, dy, z, q] = drops[i];
      const px = (dx + p.seed * .000137) % 1, py = (dy + p.seed * .000291) % 1;
      const at = (speed) => ((py + t * speed * p.speed * z) % 1) * (H + 60) - 30;
      const sway = Math.sin(t * z + i) * 18;
      c.globalAlpha = .35 + q * .5;
      if (kind === 'rain' || kind === 'drizzle') {
        const y = at(kind === 'rain' ? .75 : .45), x = ((px * 1.2 - y / H * .12) % 1) * W, l = 22 * z;
        c.strokeStyle = i % 3 ? p.soft : p.mid; c.lineWidth = 1.3;
        c.beginPath(); c.moveTo(x, y); c.lineTo(x + l * .16, y - l); c.stroke();
      } else if (kind === 'trails') {
        const cx = W * .72, cy = H * .3, far = Math.hypot(W, H), a = px * TAU + t * .03;
        c.strokeStyle = [p.soft, p.pop, p.pop2][i % 3]; c.lineWidth = z;
        c.beginPath(); c.arc(cx, cy, 30 + Math.sqrt(py) * far * .8, a, a + .05 + q * .22); c.stroke();
      } else if (kind === 'stars') {
        c.globalAlpha = .3 + .6 * Math.abs(Math.sin(t * z + i));
        dot(c, px * W, py * H, z * 1.3, i % 4 ? p.soft : p.pop);
      } else if (kind === 'snow') {
        dot(c, px * W + sway, at(.06), 1 + z * 2.2, p.soft);
      } else if (kind === 'embers') {
        dot(c, px * W + sway, H - at(.09), z * 2, i % 2 ? p.pop : p.pop2);
      } else if (kind === 'bubbles') {
        c.strokeStyle = p.soft; c.lineWidth = 1.5;
        c.beginPath(); c.arc(px * W + sway, H - at(.035), 3 + z * 7, 0, TAU); c.stroke();
      } else { // petals, leaves and confetti
        if (i % 2) continue;
        const color = kind === 'leaves' ? (q > .5 ? p.mid : p.pop2) : [p.pop, p.pop2, p.soft][i % 3];
        c.save(); c.translate(px * W + sway, at(.05)); c.rotate(t * z + i);
        if (kind === 'confetti') { c.fillStyle = color; c.fillRect(-4, -2, 8, 4); }
        else oval(c, 0, 0, 7 * z, 3.5 * z, 0, color);
        c.restore();
      }
    }
    c.globalAlpha = 1;
  }

  // ---------------------------------------------------------------- composing

  function sky(c, W, H, p) {
    const g = c.createLinearGradient(0, 0, 0, H);
    g.addColorStop(0, p.bg); g.addColorStop(1, p.sky);
    c.fillStyle = g; c.fillRect(0, 0, W, H);
  }

  // Floating objects keep to the edges so the middle stays easy to read. The
  // things named in the title come first and are a little larger.
  function float(c, W, H, t, p, things, count, size, alpha, gutter) {
    const r = seeded(p.seed + 1);
    const mix = [...things].sort(() => r() - .5);
    for (let i = 0; i < count; i++) {
      const named = p.words.length && i % 5 < Math.min(3, p.words.length + 1);
      const name = named ? p.words[i % p.words.length] : mix[i % mix.length];
      const side = i % 2, depth = r();
      const x = (side ? .99 - r() * gutter : .01 + r() * gutter) * W + Math.sin(t * .25 * p.speed + i * 2) * 10;
      const y = H * .12 + ((i + .1 + r() * .8) / count) * H * .74 + Math.sin(t * (.4 + depth * .4) * p.speed + i) * 10;
      const s = size * (.5 + depth * .85) * (name === 'star' ? .55 : 1) * (named ? 1.3 : 1);
      // The words sit on the left of the new tab page, so art is fainter there.
      drawObject(c, name, x, y, s, p, t + i, Math.sin(t * .5 * p.speed + i) * .12 + (r() - .5) * .4, side ? alpha : alpha * .75);
    }
  }

  // The full scene. mode is 'page' (behind a website) or 'tab' (new tab page).
  function backdrop(c, W, H, t, p, mode) {
    const s = SCENES[p.scene] || SCENES.midnight;
    const tab = mode === 'tab';
    sky(c, W, H, p);
    coverSky(c, W, H, t, p, tab ? .85 : .7);
    fall(c, s.fall, W, H, t, p, tab ? 1 : .6);
    const unit = Math.min(W, H);
    const heroX = W * (tab ? .4 + p.heroX * .12 : .9 + p.heroX * .05);
    const heroY = H * (tab ? .17 + p.heroY * .06 : .14 + p.heroY * .1);
    drawObject(c, s.hero, heroX, heroY, unit * (tab ? .085 : .09), p, t, 0, .9);
    float(c, W, H, t, p, s.things, (tab ? 11 : 8) + p.count, unit * .04, tab ? .95 : .6, tab ? .16 : .035);
    coverPieces(c, W, H, t, p, unit * (tab ? .032 : .034), tab ? .14 : .03, tab ? .95 : .7);
    if (tab) GROUND[s.ground](c, W, H, H * .2 * p.height, p, t);
  }

  // Art drawn over a website: a low strip of ground and one object in the corner.
  function foreground(c, W, H, t, p) {
    const s = SCENES[p.scene] || SCENES.midnight;
    c.clearRect(0, 0, W, H);
    c.save();
    c.globalAlpha = .8;
    GROUND[s.ground](c, W, H, 30 * p.height, p, t);
    drawObject(c, p.words[0] || s.corner, 34, H - 44, 28, p, t, Math.sin(t * 1.3 * p.speed) * .04);
    c.restore();
  }

  // A still picture for Chrome's tab strip. Kept deep so white text reads.
  function strip(c, W, H, p) {
    const s = SCENES[p.scene] || SCENES.midnight;
    const g = c.createLinearGradient(0, 0, W, 0);
    const tone = (L, hue) => ok(+L.toFixed(3), hue === p.a ? p.chroma : p.accent, hue);
    const L = p.chromeL, back = Math.max(.08, L - .05);
    g.addColorStop(0, tone(back, p.a)); g.addColorStop(.7, tone(back, p.a)); g.addColorStop(1, tone(back, p.b));
    c.fillStyle = g; c.fillRect(0, 0, W, H);
    const dim = { ...p, deep: tone(Math.max(.05, L - .16), p.a), mid: tone(L + .08, p.a), pop: tone(Math.min(.85, L + .3), p.b), pop2: tone(Math.min(.75, L + .18), p.a), soft: ok(.86, Math.min(p.accent, .05), p.b) };
    const r = seeded(p.seed + 2);
    c.save(); c.globalAlpha = .85;
    for (let x = 250, i = 0; x < W; x += 70 + r() * 70, i++) {
      const name = p.words.length && i % 3 === 0 ? p.words[i % p.words.length] : s.things[(i + p.seed) % s.things.length];
      if (i % 4 === 1) {
        coverPiece(c, x, 16 + r() * 28, 11 + r() * 8, dim, SHAPES[p.scene] || 'circle', (r() - .5) * .5, [r(), r(), .35 + r() * .3], 1);
        continue;
      }
      drawObject(c, name, x, 14 + r() * 34, (name === 'star' ? 6 : 11) + r() * 8, dim, i, (r() - .5) * .6);
    }
    c.globalAlpha = .7;
    GROUND[s.ground](c, W, H, 34, dim, 2);
    c.restore();
  }

  // ----------------------------------------------------------- song changes

  const calm = () => matchMedia('(prefers-reduced-motion: reduce)').matches;

  // The new look sweeps over the old one in a growing circle from x, y.
  function transition(update, x, y) {
    if (calm() || document.hidden || !document.startViewTransition) return update();
    const root = document.documentElement;
    root.style.setProperty('--ag-x', `${x}px`);
    root.style.setProperty('--ag-y', `${y}px`);
    root.setAttribute('data-ag-wipe', '');
    const sweep = document.startViewTransition(update);
    sweep.ready.catch(() => {});
    sweep.finished.catch(() => {}).finally(() => root.removeAttribute('data-ag-wipe'));
  }

  // Rings, and the new song's objects and cover pieces, flying out from x, y.
  function burst(parent, x, y, p) {
    if (calm() || document.hidden) return;
    const canvas = document.createElement('canvas');
    canvas.style.cssText = 'position:fixed;left:0;top:0;width:100vw;height:100vh;z-index:2147483647;pointer-events:none';
    const W = canvas.width = innerWidth, H = canvas.height = innerHeight;
    parent.append(canvas);
    const c = canvas.getContext('2d');
    const scene = SCENES[p.scene] || SCENES.midnight;
    const things = [...p.words, ...scene.things];
    const r = seeded(p.seed + 9);
    const reach = Math.min(Math.hypot(W, H) * .75, 1300);
    const bits = Array.from({ length: 34 }, (_, i) => ({
      angle: r() * TAU, far: reach * (.3 + r() * .7), size: 12 + r() * 30, spin: (r() - .5) * 6,
      name: things[i % things.length], piece: i % 4 === 0, crop: [r(), r(), .3 + r() * .35]
    }));
    const start = performance.now();
    (function step(now) {
      const q = Math.min(1, Math.max(0, (now - start) / 1500));
      if (q >= 1 || !canvas.isConnected) return canvas.remove();
      const out = 1 - (1 - q) ** 3;
      const fade = q < .6 ? 1 : (1 - q) / .4;
      c.clearRect(0, 0, W, H);
      [p.pop, p.pop2, p.soft].forEach((color, i) => {
        const ring = Math.max(0, out - i * .09);
        c.globalAlpha = (1 - ring) * .8; c.strokeStyle = color; c.lineWidth = 18 * (1 - ring) + 2;
        c.beginPath(); c.arc(x, y, ring * reach, 0, TAU); c.stroke();
      });
      c.globalAlpha = 1;
      for (const b of bits) {
        const px = x + Math.cos(b.angle) * b.far * out;
        const py = y + Math.sin(b.angle) * b.far * out + q * q * 120;
        const size = b.size * (.4 + out * .8);
        if (b.piece && cover) coverPiece(c, px, py, size, p, SHAPES[p.scene] || 'circle', b.spin * q, b.crop, fade);
        else drawObject(c, b.name, px, py, size, p, q * 3, b.spin * q, fade);
      }
      requestAnimationFrame(step);
    })(start);
  }

  return { transition, burst, SCENES, OBJECTS, theme, pickScene, setCover, backdrop, foreground, strip, drawObject, sky };
})();
AFTERGLOW_FILE

cat > page.js <<'AFTERGLOW_FILE'
// Afterglow page theming. Looks at what each element is (surface, text, link,
// button, field, line) and tags it. A style sheet then colors the tags from
// variables, so a new song only changes the variables, and turning Afterglow
// off only removes the sheet and the tags.

globalThis.AGPage ||= (() => {
  const TAGS = ['data-ag-bg', 'data-ag-fg', 'data-ag-bd', 'data-ag-head', 'data-ag-flat', 'data-ag-icon', 'data-ag-before', 'data-ag-after'];
  const S = ':not(#_):not(#_)'; // Outranks the site's own selectors.

  const rule = (attr, value, body) => `[${attr}="${value}"]${S} { ${body} }`;
  const CSS = [
    ...['panel', 'bar', 'card', 'field', 'btn', 'deep'].map((r) =>
      rule('data-ag-bg', r, `background-color: var(--ag-${r}) !important;`)),
    rule('data-ag-bg', 'page', 'background-color: transparent !important;'),
    rule('data-ag-bg', 'ink', 'background-color: var(--ag-text) !important;'),
    // Dark boxes stay dark in every theme, so their text is always pale.
    rule('data-ag-fg', 'ondeep', 'color: #f6f4f1 !important;'),
    ...[['text', 'text'], ['muted', 'muted'], ['link', 'link'], ['link2', 'link2'], ['head', 'head'], ['btn', 'btnText']]
      .map(([r, v]) => rule('data-ag-fg', r, `color: var(--ag-${v}) !important; -webkit-text-fill-color: currentColor !important; text-shadow: none !important;`)),
    rule('data-ag-fg', 'icon', 'fill: var(--ag-text) !important; color: var(--ag-text) !important;'),
    rule('data-ag-bd', 'line', 'border-color: var(--ag-line) !important;'),
    // A strip that fades into the page's own color fades into the theme's.
    ...['', 'before', 'after'].flatMap((part) => [['down', 'bottom'], ['up', 'top']].map(([way, to]) =>
      `[data-ag-${part || 'bg'}="fade${way}"]${S}${part && `::${part}`} { background-color: transparent !important; ` +
      `background-image: linear-gradient(to ${to}, transparent, var(--ag-bg) 45%) !important; }`)),
    `[data-ag-head]${S} { font-family: var(--ag-font) !important; }`,
    `[data-ag-flat]${S} { background-image: none !important; box-shadow: none !important; }`,
    `[data-ag-icon]${S} { filter: invert(.88) hue-rotate(180deg) !important; }`,
    `[data-ag-bg]${S}::placeholder { color: var(--ag-muted) !important; }`
  ].join('\n');

  const SKIP = /^(HEAD|SCRIPT|STYLE|LINK|META|TITLE|NOSCRIPT|TEMPLATE|IMG|VIDEO|CANVAS|IFRAME|PICTURE|SOURCE|BR|OBJECT|EMBED)$/;
  const probe = new OffscreenCanvas(1, 1).getContext('2d', { willReadFrequently: true });
  const seen = new Map();

  function rgba(color) {
    let v = seen.get(color);
    if (v) return v;
    const m = color.match(/^rgba?\(([\d.]+), ([\d.]+), ([\d.]+)(?:, ([\d.]+))?\)$/);
    if (m) v = [+m[1], +m[2], +m[3], m[4] === undefined ? 1 : +m[4]];
    else {
      probe.clearRect(0, 0, 1, 1); probe.fillStyle = color; probe.fillRect(0, 0, 1, 1);
      const d = probe.getImageData(0, 0, 1, 1).data;
      v = [d[0], d[1], d[2], d[3] / 255];
    }
    if (seen.size > 2000) seen.clear();
    seen.set(color, v);
    return v;
  }
  const light = ([r, g, b]) => (r * .3 + g * .59 + b * .11) / 255;
  const chroma = ([r, g, b]) => Math.max(r, g, b) - Math.min(r, g, b);
  const vivid = (c) => chroma(c) > 70;

  let sheet = null;
  let observer = null;
  let dark = true;
  let pageLight = 1;
  let siteDark = null;
  let api = {};
  let queue = new Set();
  let timer = 0;
  const roots = new Set();

  const ownText = (el) => {
    for (const n of el.childNodes) if (n.nodeType === 3 && n.nodeValue.trim()) return true;
    return false;
  };
  const parentOf = (el) => el.parentElement || el.getRootNode().host || null;

  // The color the site itself painted behind an element.
  function behind(el, styles) {
    for (let node = el; node && node !== document.documentElement; node = parentOf(node)) {
      const s = styles(node);
      const bg = rgba(s.backgroundColor);
      if (bg[3] > .5) return { color: bg, own: node !== document.body };
      if (s.backgroundImage.includes('url(')) return { color: null, own: true };
    }
    return { color: null, own: false };
  }

  // A video player keeps its own look, controls included.
  function players() {
    const found = [];
    found.push(...document.querySelectorAll('.html5-video-player, .video-js, .jwplayer'));
    for (const video of document.querySelectorAll('video')) {
      const box = video.getBoundingClientRect();
      if (box.width < 120) continue;
      let node = video;
      while (node.parentElement && node.parentElement !== document.body) {
        const up = node.parentElement.getBoundingClientRect();
        if (up.width > box.width * 1.1 || up.height > box.height * 1.15) break;
        node = node.parentElement;
      }
      found.push(node === video ? video.parentElement : node);
    }
    return found;
  }

  // 'fadeup' or 'fadedown' for a gradient running from nothing to the color the
  // page itself was painted in, and null for any other background.
  function scrim(image) {
    if (!image.startsWith('linear-gradient(') || image.includes('url(')) return null;
    const stops = (image.match(/rgba?\([^)]*\)/g) || []).map(rgba);
    const painted = stops.filter((c) => c[3] > .9);
    if (!painted.length || !stops.some((c) => c[3] < .05)) return null;
    if (!painted.every((c) => chroma(c) < 30 && Math.abs(light(c) - pageLight) < .1)) return null;
    let up = stops[0][3] >= .05;
    if (/^linear-gradient\((to top|0deg)/.test(image)) up = !up;
    return up ? 'fadeup' : 'fadedown';
  }

  function classify(el, styles, W, H) {
    const tag = el.tagName;
    const out = {};
    const s = styles(el);
    if (el instanceof SVGElement) {
      const fill = rgba(s.fill.startsWith('url') ? 'transparent' : s.fill);
      if (fill[3] > .5 && chroma(fill) < 40 && (dark ? light(fill) < .5 : light(fill) > .85)) out['data-ag-fg'] = 'icon';
      return out;
    }
    if (tag === 'IMG') {
      const src = el.currentSrc || el.src;
      if (dark && el.height <= 32 && el.width <= 200 && /\.svg|^data:image\/svg/.test(src)) out['data-ag-icon'] = '';
      return out;
    }
    if (SKIP.test(tag)) return out;

    const bg = rgba(s.backgroundColor);
    const color = rgba(s.color);
    const image = s.backgroundImage;
    // The black behind a video belongs to the video.
    // Only the box fitted around the picture counts, never a whole dark page
    // that merely has a video somewhere on it.
    if (bg[3] > .8 && light(bg) < .12 && tag !== 'BODY' && tag !== 'HTML') {
      const picture = el.querySelector('video')?.getBoundingClientRect();
      const around = picture && el.getBoundingClientRect();
      if (picture && picture.width > 200 && around.height <= picture.height * 1.3 + 20) return out;
    }
    const field = tag === 'TEXTAREA' || tag === 'SELECT' ||
      (tag === 'INPUT' && !/^(checkbox|radio|range|color|file|image|hidden|submit|button|reset)$/.test(el.type));
    const button = tag === 'BUTTON' || el.getAttribute('role') === 'button' ||
      (tag === 'INPUT' && /^(submit|button|reset)$/.test(el.type));
    const masked = s.maskImage !== 'none' || s.webkitMaskImage !== 'none';
    let surface = null;
    let overlay = false;

    const rect = el.getBoundingClientRect();
    if (rect.width > W * .3) {
      for (const part of ['before', 'after']) {
        const pseudo = getComputedStyle(el, `::${part}`);
        const fade = pseudo.content !== 'none' && scrim(pseudo.backgroundImage);
        if (fade) out[`data-ag-${part}`] = fade;
      }
    }
    const fade = rect.width > W * .3 && scrim(image);

    // ---- backgrounds
    if (masked && bg[3] > .3) {
      surface = 'ink'; // An icon painted through a mask.
    } else if (fade) {
      surface = fade;
    } else if (field) {
      // A see-through box inside a styled wrapper stays see-through.
      surface = bg[3] > .05 || parseFloat(s.borderTopWidth) ? 'field' : null;
    } else if (bg[3] > .05 || (image.includes('gradient(') && !image.includes('url('))) {
      const box = el.getBoundingClientRect();
      const solid = bg[3] > .05;
      // See-through dark layers sit on pictures. Leave them alone.
      // So do see-through layers floating over thumbnails and players.
      // On a dark site, an ordinary translucent button is not such a layer.
      const plainButton = button && pageLight < .35 && s.position !== 'absolute';
      overlay = solid && bg[3] < .9 && ((light(bg) < .35 && light(color) > .7 && !plainButton) ||
        (s.position === 'absolute' && !ownText(el)));
      // Gradients that fade to nothing are decoration over something else.
      const fades = !solid && /transparent|rgba\([^)]*, 0(\.\d+)?\)/.test(image);
      // A strip that fades into white would glow on a dark page.
      if (fades && /rgba?\(2[45]\d, 2[45]\d, 2[45]\d/.test(image) && el.textContent.length < 40) out['data-ag-flat'] = '';
      if (!overlay && !fades && tag !== 'BODY' && tag !== 'HTML') {
        const small = box.width * box.height < 70000 && box.height < 90;
        const sticks = s.position === 'fixed' || s.position === 'sticky';
        // A dark bar on a light page stays deep, so white logos still show.
        if (!dark && pageLight > .6 && solid && bg[3] > .8 && light(bg) < .28 && box.width > W * .6) surface = 'deep';
        else if ((solid && vivid(bg) && small) || (button && solid && small && Math.abs(light(bg) - pageLight) > .45)) surface = 'btn';
        else if (box.width >= W * .96 && box.height >= H * .9 && !sticks) surface = 'page';
        else if (sticks || tag === 'HEADER' || tag === 'DIALOG') surface = 'bar';
        else if (box.width < 4 || box.height < 4) surface = null;
        else if (solid && Math.abs(light(bg) - pageLight) > .025) surface = 'card';
        else surface = 'panel';
        if (surface && image.includes('gradient(') && !image.includes('url(')) out['data-ag-flat'] = '';
      }
    }
    // A wide column of text with nothing painted behind it gets a sheet, so
    // the scene never runs under the words.
    if (!surface && /^(BODY|MAIN|ARTICLE|DIV|SECTION)$/.test(tag)) {
      const box = el.getBoundingClientRect();
      const main = tag === 'MAIN' || tag === 'ARTICLE' || el.getAttribute('role') === 'main' || tag === 'BODY';
      if (main && box.width > W * .3 && box.width < W * .96 && box.height > H * .6 && el.textContent.length > 200) {
        surface = 'panel';
      }
    }
    if (surface) out['data-ag-bg'] = surface;

    // ---- text
    if (!overlay && (ownText(el) || field || button || tag === 'A' || tag === 'BODY' || el.shadowRoot)) {
      const back = behind(el, styles);
      // Pale text with no surface of its own is sitting on a picture.
      const onPicture = light(color) > .8 && pageLight > .6 && !back.own;
      // Badges and captions on see-through dark layers stay as the site made them.
      const inImage = (back.color === null && back.own) ||
        (back.color && back.color[3] < .95 && light(back.color) < .35 && light(color) > .7);
      if (!onPicture && !inImage) {
        const heading = el.closest('h1,h2,h3');
        const onDeep = !dark && pageLight > .6 && back.color && back.color[3] > .8 &&
          light(back.color) < .28 && light(color) > .7;
        // Only a button-sized control counts, not a whole clickable banner.
        // Solid dark buttons on a light site count too, not only colorful ones.
        const press = back.color && (vivid(back.color) || (back.color[3] > .8 && Math.abs(light(back.color) - pageLight) > .45)) &&
          el.closest('a,button,[role="button"]');
        const inButton = press && press.offsetWidth * press.offsetHeight < 70000 && press.offsetHeight < 90;
        const onButton = surface === 'btn' || inButton;
        if (onDeep && !onButton) out['data-ag-fg'] = 'ondeep';
        else if (onButton) out['data-ag-fg'] = 'btn';
        else if (el.closest('a[href]')) out['data-ag-fg'] = 'link';
        else if (heading) out['data-ag-fg'] = 'head';
        else if (vivid(color)) out['data-ag-fg'] = el.closest('pre,code') && color[0] < color[2] ? 'link2' : 'link';
        else if (tag !== 'BODY' && Math.abs(light(color) - (back.color ? light(back.color) : pageLight)) < .52) out['data-ag-fg'] = 'muted';
        else out['data-ag-fg'] = 'text';
      }
    }

    // ---- lines and headline type
    if (parseFloat(s.borderTopWidth) || parseFloat(s.borderBottomWidth) || parseFloat(s.borderLeftWidth)) {
      const edge = rgba(parseFloat(s.borderTopWidth) ? s.borderTopColor : s.borderBottomColor);
      if (edge[3] > .05) out['data-ag-bd'] = 'line';
    }
    if (/^H[123]$/.test(tag)) out['data-ag-head'] = '';
    return out;
  }

  // Tags a list of elements. The theme is switched off while reading so that we
  // see the site's own colors. All of it happens before the next paint.
  function paint(elements) {
    if (!sheet || !elements.length) return;
    const quiet = document.createElement('style');
    quiet.textContent = '*, *::before, *::after { transition: none !important; }';
    document.documentElement.append(quiet);
    sheet.disabled = true;
    const mode = document.documentElement.getAttribute('data-afterglow');
    document.documentElement.removeAttribute('data-afterglow');

    const cache = new Map();
    const styles = (el) => cache.get(el) || (cache.set(el, getComputedStyle(el)), cache.get(el));
    const rootBg = rgba(styles(document.documentElement).backgroundColor);
    const bodyBg = document.body ? rgba(styles(document.body).backgroundColor) : rootBg;
    const scheme = styles(document.documentElement).colorScheme;
    // With nothing painted behind it, pale body text also means a dark site.
    const ink = document.body ? light(rgba(styles(document.body).color)) : 0;
    pageLight = rootBg[3] > .5 ? light(rootBg) : bodyBg[3] > .5 ? light(bodyBg)
      : scheme === 'dark' || ink > .7 ? 0 : 1;
    if (document.body && (pageLight < .4) !== siteDark) {
      siteDark = pageLight < .4;
      setTimeout(() => api.onMode?.(siteDark));
    }

    const skip = players();
    const W = innerWidth, H = innerHeight;
    const results = elements.map((el) =>
      !el.isConnected || el.id === 'afterglow-root' || skip.some((p) => p?.contains(el))
        ? null : classify(el, styles, W, H));

    sheet.disabled = false;
    if (mode) document.documentElement.setAttribute('data-afterglow', mode);
    elements.forEach((el, i) => {
      const tags = results[i];
      if (!tags) return;
      for (const name of TAGS) {
        if (name in tags) {
          if (el.getAttribute(name) !== tags[name]) el.setAttribute(name, tags[name]);
        } else if (el.hasAttribute(name)) el.removeAttribute(name);
      }
    });
    document.documentElement.offsetWidth; // Apply before transitions return.
    quiet.remove();
  }

  // Everything under a node, including what is inside web components.
  function collect(node, into) {
    if (node.nodeType === 1) {
      if (node.id === 'afterglow-root') return into;
      into.push(node);
      if (node.shadowRoot) adopt(node.shadowRoot, into);
    }
    const walker = document.createTreeWalker(node, NodeFilter.SHOW_ELEMENT);
    for (let el = walker.nextNode(); el; el = walker.nextNode()) {
      if (el.id === 'afterglow-root') continue;
      into.push(el);
      if (el.shadowRoot) adopt(el.shadowRoot, into);
    }
    return into;
  }

  function adopt(root, into) {
    if (!roots.has(root)) {
      roots.add(root);
      root.adoptedStyleSheets = [...root.adoptedStyleSheets, sheet];
      watch(root);
    }
    collect(root, into);
  }

  const watch = (root) => observer.observe(root, {
    subtree: true, childList: true, characterData: false, attributes: true,
    attributeFilter: ['class', 'style', 'open', 'hidden', 'aria-expanded', 'aria-selected', 'dark', 'data-theme', 'data-color-mode']
  });

  function flush() {
    timer = 0;
    const list = [];
    for (const [node, deep] of queue) {
      if (list.length > 6000) break;
      if (!node.isConnected) continue;
      if (deep) collect(node, list);
      else list.push(node, ...[...node.children].slice(0, 40));
    }
    queue = new Map();
    paint([...new Set(list)]);
    observer?.takeRecords();
  }

  const siteMode = () => ['class', 'dark', 'data-theme', 'data-color-mode']
    .map((name) => document.documentElement.getAttribute(name)).join('|');
  let mode = '';
  let again = 0;

  function onMutations(records) {
    for (const r of records) {
      if (r.type === 'childList') {
        for (const n of r.addedNodes) if (n.nodeType === 1) queue.set(n, true);
      } else if (r.target === document.documentElement) {
        // The site switched its own light or dark mode: read every color again.
        const now = siteMode();
        if (now !== mode) {
          mode = now;
          clearTimeout(again);
          again = setTimeout(scan, 250);
        }
      } else if (!queue.get(r.target)) {
        queue.set(r.target, false);
      }
    }
    // Soon enough not to be seen, without slowing down busy pages.
    if (queue.size && !timer) timer = setTimeout(flush, 120);
  }

  // Large pages are done a piece at a time so scrolling never stalls.
  let job = 0;
  function scan() {
    if (!sheet || !document.body) return;
    const all = collect(document.documentElement, []);
    const mine = ++job;
    let at = 0;
    (function next() {
      if (mine !== job || !sheet) return;
      paint(all.slice(at, at += 2500));
      observer?.takeRecords();
      if (at < all.length && at < 30000) setTimeout(next, 30);
    })();
  }

  function setColors(theme) {
    const style = document.documentElement.style;
    for (const name of ['bg', 'panel', 'bar', 'card', 'field', 'deep', 'text', 'muted', 'line', 'link', 'link2', 'head', 'btn', 'btnText', 'font']) {
      style.setProperty(`--afterglow-ag-${name}`, theme[name]);
      style.setProperty(`--ag-${name}`, theme[name]);
    }
  }

  function start(theme) {
    const flipped = dark !== theme.dark;
    dark = theme.dark;
    setColors(theme);
    if (sheet) {
      if (flipped) scan(); // Which icons need help depends on light or dark.
      return;
    }
    sheet = new CSSStyleSheet();
    sheet.replaceSync(CSS);
    document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
    queue = new Map();
    observer = new MutationObserver(onMutations);
    mode = siteMode();
    watch(document.documentElement);
    scan();
  }

  function stop() {
    siteDark = null;
    clearTimeout(again);
    job++;
    clearTimeout(timer);
    timer = 0;
    observer?.disconnect();
    observer = null;
    const all = [document, ...roots];
    for (const root of all) {
      try {
        root.adoptedStyleSheets = root.adoptedStyleSheets.filter((x) => x !== sheet);
      } catch { /* The root is gone. */ }
      for (const el of root.querySelectorAll(TAGS.map((t) => `[${t}]`).join(','))) {
        for (const name of TAGS) el.removeAttribute(name);
      }
    }
    roots.clear();
    sheet = null;
    const style = document.documentElement.style;
    for (const name of [...style]) if (name.startsWith('--ag-')) style.removeProperty(name);
  }

  api = { start, stop, scan, TAGS };
  return api;
})();
AFTERGLOW_FILE

cat > content.js <<'AFTERGLOW_FILE'
// Afterglow content script: reads the current track when this tab is the one
// playing, and transforms every page: color wash, neon frame, cursor and HUD.

(() => {
  // This file runs again on every toggle. Leave a working copy alone, and
  // clean up after one that was cut off by an extension update.
  if (globalThis.__afterglow?.isAlive()) return;
  erase();

  function erase() {
    globalThis.AGPage?.stop();
    document.getElementById('afterglow-root')?.remove();
    for (const el of document.querySelectorAll('[data-ag-bg],[data-ag-fg],[data-ag-bd],[data-ag-head],[data-ag-flat],[data-ag-icon]')) {
      for (const name of globalThis.AGPage?.TAGS || []) el.removeAttribute(name);
    }
    const page = document.documentElement;
    page.removeAttribute('data-afterglow');
    for (const name of [...page.style]) {
      if (name.startsWith('--afterglow-')) page.style.removeProperty(name);
    }
  }

  // ------------------------------------------------------- reading the track

  const text = (selector) => document.querySelector(selector)?.textContent?.trim() || '';
  const image = (selector) => document.querySelector(selector)?.src || '';

  function largestArtwork(artwork) {
    const area = ({ sizes }) => {
      const [w, h] = (sizes || '').toLowerCase().split('x').map(Number);
      return w * h || 0;
    };
    return [...(artwork || [])].sort((a, b) => area(b) - area(a))[0]?.src || '';
  }

  // Backups for the moments when a site has not filled in Media Session.
  function readFromPage() {
    const host = location.hostname;
    if (host === 'open.spotify.com') {
      return {
        title: text('[data-testid="context-item-info-title"]') || text('[data-testid="context-item-link"]'),
        artist: text('[data-testid="context-item-info-subtitles"]') || text('[data-testid="context-item-info-artist"]'),
        art: image('[data-testid="now-playing-widget"] img')
      };
    }
    if (host === 'music.youtube.com') {
      return {
        title: text('ytmusic-player-bar .title'),
        artist: text('ytmusic-player-bar .byline a'),
        art: image('ytmusic-player-bar img.image')
      };
    }
    if (host === 'www.youtube.com') {
      const id = new URLSearchParams(location.search).get('v');
      return {
        title: text('ytd-watch-metadata h1'),
        artist: text('ytd-watch-metadata ytd-channel-name a'),
        art: id ? `https://i.ytimg.com/vi/${encodeURIComponent(id)}/hqdefault.jpg` : ''
      };
    }
    if (/(^|\.)soundcloud\.com$/.test(host)) {
      const cover = document.querySelector('.playbackSoundBadge__avatar span.sc-artwork');
      const url = cover?.style.backgroundImage.match(/url\(["']?(.+?)["']?\)/)?.[1] || '';
      return {
        title: document.querySelector('.playbackSoundBadge__titleLink')?.title || '',
        artist: text('.playbackSoundBadge__lightLink'),
        art: url.replace(/-t\d+x\d+\./, '-t500x500.')
      };
    }
    return {};
  }

  function readTrack() {
    const session = navigator.mediaSession?.metadata;
    const page = session?.title ? {} : readFromPage();
    const tabTitle = document.title
      .replace(/^\(\d+\)\s*/, '')
      .replace(/\s+[-|–]\s+(YouTube|YouTube Music|SoundCloud|Spotify)$/i, '');
    return {
      title: session?.title || page.title || tabTitle || location.hostname,
      artist: session?.artist || page.artist || '',
      art: largestArtwork(session?.artwork) || page.art || ''
    };
  }

  const spotify = location.hostname === 'open.spotify.com';

  function readProgress() {
    const players = [...document.querySelectorAll('video, audio')]
      .filter((item) => Number.isFinite(item.duration) && item.duration > 0 && item.currentTime > 0);
    const player = players.find((item) => !item.paused) || players[0];
    return player ? {
      position: player.currentTime, duration: player.duration, at: Date.now(), moving: !player.paused
    } : null;
  }

  const positionNow = ({ position, duration, at, moving }) =>
    Math.min(duration, position + (moving ? (Date.now() - at) / 1000 : 0));

  // True when playback was seeked, paused or resumed, not just playing on.
  function jumped(before, after) {
    if (!before || !after) return before !== after;
    return before.moving !== after.moving || before.duration !== after.duration ||
      Math.abs(positionNow(before) - after.position) > 2;
  }

  let watchTimer = 0;
  let lastTrack = '';
  let lastProgress = null;

  function stopWatching() {
    clearInterval(watchTimer);
    watchTimer = 0;
  }

  function takeReading() {
    const track = readTrack();
    lastTrack = JSON.stringify(track);
    lastProgress = readProgress();
    return { ...track, progress: lastProgress };
  }

  function startWatching() {
    stopWatching();
    watchTimer = setInterval(() => {
      if (!chrome.runtime?.id) return dispose();
      if (JSON.stringify(readTrack()) === lastTrack && !jumped(lastProgress, readProgress())) return;
      chrome.runtime.sendMessage({ type: 'track', found: takeReading() }).catch(() => {});
    }, 1000);
    return takeReading();
  }

  // Each site's own play and skip buttons.
  const PRESS = {
    'www.youtube.com': { playpause: '.ytp-play-button', next: '.ytp-next-button', previous: '.ytp-prev-button' },
    'music.youtube.com': { playpause: '#play-pause-button', next: '.next-button', previous: '.previous-button' },
    'open.spotify.com': {
      playpause: '[data-testid="control-button-playpause"]',
      next: '[data-testid="control-button-skip-forward"]', previous: '[data-testid="control-button-skip-back"]'
    },
    'soundcloud.com': { playpause: '.playControl', next: '.skipControl__next', previous: '.skipControl__previous' }
  };

  function press(action) {
    const button = document.querySelector(PRESS[location.hostname]?.[action] || 'none');
    if (button && button.offsetParent !== null) return button.click();
    // Anywhere else, drive the player itself.
    const players = [...document.querySelectorAll('video, audio')].filter((item) => item.duration > 0);
    const player = players.find((item) => !item.paused) || players[0];
    if (!player) return;
    if (action === 'previous') player.currentTime = 0;
    if (action === 'playpause') player.paused ? player.play().catch(() => {}) : player.pause();
  }

  function onMessage(message, _sender, respond) {
    if (message?.type === 'press') press(message.action);
    if (message?.type === 'watch') respond(spotify ? startWatching() : null);
    if (message?.type === 'unwatch') stopWatching();
    if (message?.type === 'ping') respond(true);
  }

  // --------------------------------------------------------------- interface

  // Two canvases: the scene behind the page, and a low strip of art over it.
  const STYLES = `
    canvas.back, canvas.front { position: fixed; left: 0; bottom: 0; width: 100vw; pointer-events: none; }
    canvas.back { top: 0; height: 100vh; z-index: -2147483647; }
    canvas.front { height: 132px; z-index: 2147483646; opacity: .96; }
    .stage .wrap { pointer-events: none; zoom: .62; position: fixed; z-index: 2147483647; right: 14px; bottom: var(--lift, 14px); display: flex; flex-direction: column; align-items: flex-end; gap: 8px; }

    .controls { display: none; gap: 6px; pointer-events: auto; }
    .on.song .controls { display: flex; }
    .on.song.collapsed .controls { display: none; }
    .stage.collapsed .wrap { zoom: .36; } /* Folded away, it is only a small record. */
    .controls button {
      all: unset; display: grid; place-items: center; width: 34px; height: 34px; border-radius: 50%; cursor: pointer;
      color: #fff; background: oklch(from var(--p) .28 calc(c * .6) h / .95);
      box-shadow: inset 0 0 0 1.5px color-mix(in srgb, var(--p) 70%, transparent), 0 6px 18px rgb(0 0 0 / .3);
      transition: transform .15s;
    }
    .controls button:hover { transform: scale(1.12); }
    .controls button:focus-visible { outline: 3px solid #fff; outline-offset: 2px; }
    .controls svg { width: 16px; height: 16px; fill: currentColor; }

    /* While a video is being watched, the art gets out of the way. */
    .watching canvas.back, .watching canvas.front { visibility: hidden; }
    .watching .wrap { opacity: .25; transition: opacity .2s; }
    .watching .wrap:hover, .watching .wrap:has(:focus-visible) { opacity: 1; }
    /* Invisible rather than removed, so its place can still be measured. */
    .covering .wrap { opacity: 0 !important; }
    .covering .wrap, .covering .wrap * { pointer-events: none !important; }
    .fullscreen { display: none; }

    .stage .hud {
      all: unset; box-sizing: border-box;
      position: relative;
      visibility: hidden; opacity: 0; pointer-events: auto; user-select: none;
      display: flex; align-items: center; padding: 10px; border-radius: 48px;
      font: 500 13px/1.3 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
      color: #fff; text-align: left;
      background: linear-gradient(115deg,
        oklch(from var(--p) .3 calc(c * .6) h / .93), oklch(from var(--s) .22 calc(c * .55) h / .95));
      -webkit-backdrop-filter: blur(26px) saturate(1.8);
      backdrop-filter: blur(26px) saturate(1.8);
      box-shadow:
        inset 0 0 0 1.5px color-mix(in srgb, var(--p) 70%, transparent),
        0 14px 44px -10px color-mix(in srgb, var(--p) 60%, #000);
      transition: opacity .35s ease;
    }
    .on.song .hud { visibility: visible; opacity: 1; }
    .stage .hud:focus-visible { outline: 3px solid #fff; outline-offset: 3px; }

    .disc {
      flex: none; position: relative; width: 76px; height: 76px; border-radius: 50%;
      background:
        conic-gradient(from 20deg, transparent 0 8%, rgb(255 255 255 / .2) 12%, transparent 17% 50%, rgb(255 255 255 / .2) 62%, transparent 67%),
        repeating-radial-gradient(circle, #17161c 0 1.5px, #08070a 1.5px 3px);
      animation: spin 5s linear infinite;
    }
    .disc canvas {
      position: absolute; inset: 14px; width: 48px; height: 48px; border-radius: 50%;
      background: linear-gradient(135deg, var(--p), var(--s));
    }
    .disc::after { content: ""; position: absolute; inset: 34px; border-radius: 50%; background: #08070a; }

    .body {
      box-sizing: border-box; width: 282px; max-width: 282px; padding: 0 20px 0 15px; overflow: hidden;
      transition: max-width .4s cubic-bezier(.3, .8, .3, 1), padding .4s cubic-bezier(.3, .8, .3, 1), opacity .2s ease;
    }
    .collapsed .body { max-width: 0; padding: 0; opacity: 0; }
    .title, .artist { display: block; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
    .title { font-size: 15px; font-weight: 700; }
    .artist { font-size: 12.5px; color: rgb(255 255 255 / .82); }
    .artist:empty { display: none; }

    .bars { display: flex; align-items: flex-end; gap: 2.5px; height: 20px; margin: 5px 0 4px; }
    .bars i {
      flex: 1; height: 100%; border-radius: 2px; transform-origin: bottom;
      background: color-mix(in oklab, var(--p), var(--s) var(--mix));
      transform: scaleY(.18); animation: bar 1s ease-in-out infinite alternate;
    }
    .time { display: flex; align-items: center; gap: 8px; font-size: 11px; font-variant-numeric: tabular-nums; }
    .rail { flex: 1; height: 3px; border-radius: 2px; overflow: hidden; background: rgb(255 255 255 / .28); }
    .rail i { display: block; height: 100%; background: #fff; transform-origin: left; transform: scaleX(0); }
    .rail[hidden] { display: none; }

    .stage:not(.on) *, .paused :is(.disc, .bars i) { animation-play-state: paused !important; }
    .paused .bars i { transform: scaleY(.12); animation: none; }

    @keyframes spin { to { transform: rotate(1turn); } }
    @keyframes bar { 0% { transform: scaleY(.15); } 40% { transform: scaleY(.7); } 65% { transform: scaleY(.35); } 100% { transform: scaleY(1); } }

    @media (prefers-reduced-motion: reduce) {
      .disc, .bars i { animation: none !important; }
      .bars i { transform: scaleY(.5); }
      .bars i:nth-child(3n) { transform: scaleY(.85); }
      .body { transition: none; }
    }
  `;

  // These players keep their controls in the bottom-right corner.
  const PLAYER_HOSTS = /^(open\.spotify\.com|music\.youtube\.com|([\w-]+\.)?soundcloud\.com)$/;

  let ui = null;
  let drawnThumb = null;

  const make = (tag, className, ...children) => {
    const node = document.createElement(tag);
    if (className) node.className = className;
    node.append(...children);
    return node;
  };

  const ICONS = {
    previous: 'M6 5h2.5v14H6zM19 5v14l-9.5-7z', next: 'M15.5 5H18v14h-2.5zM5 5l9.5 7L5 19z',
    play: 'M7 4v16l13-8z', pause: 'M6.5 5h4v14h-4zM13.5 5h4v14h-4z'
  };

  // Built node by node, since some sites forbid setting HTML from text.
  function control(action, label, shape) {
    const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    svg.setAttribute('viewBox', '0 0 24 24');
    const path = document.createElementNS('http://www.w3.org/2000/svg', 'path');
    path.setAttribute('d', ICONS[shape]);
    svg.append(path);
    const button = make('button', '', svg);
    button.type = 'button';
    button.setAttribute('aria-label', label);
    button.addEventListener('click', () => {
      if (!chrome.runtime?.id) return dispose();
      chrome.runtime.sendMessage({ type: 'control', action }).catch(() => {});
    });
    return button;
  }

  // Sizeable videos on screen, playing or paused.
  const videosShown = () => [...document.querySelectorAll('video')].filter((video) => {
    const box = video.getBoundingClientRect();
    // A hover preview is not something being watched.
    if (video.closest('#inline-preview-player, ytd-video-preview, ytd-thumbnail')) return false;
    if (video.muted && box.width * box.height < innerWidth * innerHeight * .25) return false;
    return !(video.muted && video.loop) && box.width >= 400 && box.height >= 220 &&
      box.bottom > 0 && box.top < innerHeight;
  });

  function watchVideo() {
    if (!ui) return;
    const videos = videosShown();
    ui.stage.classList.toggle('watching',
      videos.some((video) => !video.paused) || Boolean(document.contentType?.startsWith('video/')));
    // The card never sits on a video, so its fullscreen button stays clear.
    const card = ui.hud.parentElement.getBoundingClientRect();
    ui.stage.classList.toggle('covering', videos.some((video) => {
      const box = video.getBoundingClientRect();
      return box.right > card.left && box.left < card.right && box.bottom > card.top && box.top < card.bottom;
    }));
    ui.stage.classList.toggle('fullscreen', Boolean(document.fullscreenElement));
  }
  const VIDEO_EVENTS = ['play', 'pause', 'ended', 'fullscreenchange'];

  function buildUI() {
    const host = make('div');
    host.id = 'afterglow-root';
    // The root is closed so pages cannot read what is playing in other tabs.
    const root = host.attachShadow({ mode: 'closed' });
    // Constructed sheets are not blocked by a site's Content Security Policy.
    const sheet = new CSSStyleSheet();
    sheet.replaceSync(STYLES);
    root.adoptedStyleSheets = [sheet];

    const art = make('canvas');
    art.width = art.height = 144;
    const title = make('span', 'title');
    const artist = make('span', 'artist');
    const bars = make('span', 'bars');
    for (let i = 0; i < 26; i++) {
      const bar = make('i');
      bar.style.setProperty('--mix', `${i * 4}%`);
      bar.style.animationDuration = `${0.55 + ((i * 7) % 11) / 16}s`;
      bar.style.animationDelay = `${-((i * 5) % 9) / 5}s`;
      bars.append(bar);
    }
    const fill = make('i');
    const rail = make('span', 'rail', fill);
    const elapsed = make('span');
    const total = make('span');
    const hud = make('button', 'hud',
      make('span', 'disc', art),
      make('span', 'body', title, artist, bars, make('span', 'time', elapsed, rail, total)));
    hud.type = 'button';
    hud.addEventListener('click', () => {
      if (!chrome.runtime?.id) return dispose();
      chrome.storage.local.set({ collapsed: !state.collapsed });
    });

    const back = make('canvas', 'back');
    const front = make('canvas', 'front');
    const toggle = control('playpause', 'Play or pause', 'pause');
    const controls = make('div', 'controls', control('previous', 'Previous song', 'previous'), toggle, control('next', 'Next song', 'next'));
    const stage = make('div', 'stage', back, front, make('div', 'wrap', controls, hud));
    if (PLAYER_HOSTS.test(location.hostname)) stage.style.setProperty('--lift', '112px');
    root.append(stage);
    document.documentElement.append(host);
    return { host, stage, hud, toggle, back, front, art, title, artist, fill, rail, elapsed, total };
  }

  // -------------------------------------------------------------- the cursor

  const cursorURL = (svg, x, y, fallback) =>
    `url("data:image/svg+xml,${encodeURIComponent(
      `<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32">${svg}</svg>`)}") ${x} ${y}, ${fallback}`;

  function makeCursors({ primary, secondary }) {
    const arrow = 'M4 3v21l5.6-5 3.9 9 4.4-1.9-3.9-8.8h7.5z';
    const blend = (from, to) =>
      `<linearGradient id="g" x2="1" y2="1"><stop stop-color="${from}"/><stop offset="1" stop-color="${to}"/></linearGradient>`;
    // The dark and white outlines keep it visible on any background.
    const outlined = (path) =>
      `<g stroke-linejoin="round" stroke-linecap="round"><path d="${path}" fill="none" stroke="#111" stroke-width="4.5"/>` +
      `<path d="${path}" fill="url(#g)" stroke="#fff" stroke-width="1.8"/></g>`;
    const beam = 'M11 5h10M16 5v22M11 27h10';
    return {
      arrow: cursorURL(blend(primary, secondary) + outlined(arrow), 4, 3, 'auto'),
      pointer: cursorURL(blend(secondary, primary) + outlined(arrow) +
        `<circle cx="25" cy="8" r="4.5" fill="${primary}" stroke="#111" stroke-width="1.5"/>`, 4, 3, 'pointer'),
      text: cursorURL(`<g fill="none" stroke-linecap="round"><path d="${beam}" stroke="#111" stroke-width="5"/>` +
        `<path d="${beam}" stroke="${primary}" stroke-width="2.6"/></g>`, 16, 16, 'text')
    };
  }

  // ------------------------------------------------------------- the scene

  let theme = null;
  let frameTimer = 0;
  const still = matchMedia('(prefers-reduced-motion: reduce)').matches;

  // About 20 pictures a second is smooth enough for drifting art and light on
  // the processor. Nothing is drawn while the tab is hidden.
  function drawScene() {
    if (!ui || !theme) return;
    const W = innerWidth, H = innerHeight;
    for (const [canvas, height] of [[ui.back, H], [ui.front, 132]]) {
      if (canvas.width !== W || canvas.height !== height) { canvas.width = W; canvas.height = height; }
    }
    const t = still ? 3 : performance.now() / 1000;
    AG.backdrop(ui.back.getContext('2d'), W, H, t, theme, 'page');
    AG.foreground(ui.front.getContext('2d'), W, 132, t, theme);
  }

  function animate() {
    clearInterval(frameTimer);
    drawScene();
    if (!still && state.track?.playing !== false) {
      frameTimer = setInterval(() => { if (!document.hidden) drawScene(); }, 66);
    }
  }
  const onResize = () => { drawScene(); watchVideo(); };

  // Drawn on a canvas because a site's image rules could block an <img>.
  async function drawThumb(thumb) {
    if (drawnThumb === thumb) return;
    drawnThumb = thumb;
    const ctx = ui.art.getContext('2d');
    if (!thumb) return ctx.clearRect(0, 0, 144, 144);
    const bytes = Uint8Array.from(atob(thumb.split(',')[1]), (c) => c.charCodeAt(0));
    const bitmap = await createImageBitmap(new Blob([bytes], { type: 'image/jpeg' }));
    if (drawnThumb === thumb) ctx.drawImage(bitmap, 0, 0, 144, 144);
    bitmap.close();
  }

  // Worn while Afterglow is on and nothing is playing.
  const IDLE = { primary: '#a78bfa', secondary: '#60a5fa', tertiary: '#f472b6', playing: true };
  const state = { enabled: false, track: null, collapsed: false, progress: null };

  const clock = (seconds) => {
    const s = Math.floor(seconds);
    const pad = (n) => String(n).padStart(2, '0');
    return s < 3600 ? `${Math.floor(s / 60)}:${pad(s % 60)}`
      : `${Math.floor(s / 3600)}:${pad(Math.floor(s / 60) % 60)}:${pad(s % 60)}`;
  };

  function renderProgress() {
    const { track, progress } = state;
    if (!ui || !track) return;
    ui.rail.hidden = !progress;
    if (progress) {
      const position = positionNow(progress);
      ui.fill.style.transform = `scaleX(${position / progress.duration})`;
      ui.elapsed.textContent = clock(position);
      ui.total.textContent = clock(progress.duration);
    } else {
      ui.elapsed.textContent = track.playing ? 'Playing' : 'Paused';
      ui.total.textContent = '';
    }
  }

  let beat = 0;
  function onBeat() {
    if (!chrome.runtime?.id) return dispose();
    if (document.hidden || !ui) return;
    watchVideo();
    renderProgress();
  }

  let lastSong = null;
  let siteDark = null; // Not known until the page has been read.

  // A new song gets an entrance. Everything else updates quietly.
  function render() {
    if (!state.enabled) return dispose();
    const { track } = state;
    const song = track ? `${track.title}|${track.artist}` : '';
    const changed = Boolean(ui && song && lastSong !== null && song !== lastSong);
    lastSong = song;
    if (!changed) return apply();
    const x = innerWidth - 110, y = innerHeight - 70; // Out of the music card.
    AG.transition(async () => {
      await AG.setCover(track.thumb || '').catch(() => {});
      if (disposed || !state.enabled) return;
      apply();
      AG.burst(ui.stage, x, y, theme);
      if (!still) {
        ui.hud.animate([{ transform: 'scale(.6) rotate(-6deg)' }, { transform: 'scale(1.12) rotate(2deg)' }, { transform: 'none' }],
          { duration: 800, easing: 'ease-out' });
      }
    }, x, y);
  }

  function apply() {
    if (!state.enabled) return dispose();
    const { track, collapsed } = state;
    const look = track || IDLE;
    const page = document.documentElement;

    if (!ui) {
      ui = buildUI();
      ui.stage.getBoundingClientRect(); // Commit the hidden state so it fades in.
      beat = setInterval(onBeat, 1000);
    } else if (!ui.host.isConnected) {
      page.append(ui.host);
    }

    const scene = look.scene || 'midnight';
    // The page keeps the site's own light or dark mode, in the song's colors.
    AGPage.onMode = (next) => {
      if (disposed || next === siteDark) return;
      siteDark = next;
      apply();
    };
    theme = AG.theme(look, scene, siteDark ?? undefined);
    ['primary', 'secondary', 'tertiary'].forEach((name, i) => {
      page.style.setProperty(`--afterglow-${name}`, theme.btn);
      ui.stage.style.setProperty(['--p', '--s', '--t'][i], theme.hud[i]);
    });
    page.style.setProperty('--afterglow-bg', theme.bg);
    // A video file opened on its own keeps Chrome's plain black player.
    if (!document.contentType?.startsWith('video/')) {
      page.setAttribute('data-afterglow', theme.dark ? 'dark' : 'light');
      AGPage.start(theme);
    }
    ui.stage.style.setProperty('--on', '#14101f');
    ui.title.style.fontFamily = theme.font;
    for (const [name, value] of Object.entries(makeCursors(look))) { // Outlined, so any color shows.
      page.style.setProperty(`--afterglow-${name}`, value);
    }
    animate();
    // The cover loads a moment later; redraw once it is ready.
    AG.setCover(track?.thumb || '').then((ready) => ready && drawScene()).catch(() => {});
    ui.stage.classList.add('on');
    ui.stage.classList.toggle('song', Boolean(track));
    ui.stage.classList.toggle('paused', !look.playing);
    ui.stage.classList.toggle('collapsed', collapsed);
    ui.toggle.querySelector('path').setAttribute('d', ICONS[look.playing ? 'pause' : 'play']);
    watchVideo();
    if (!track) return;

    const label = track.artist ? `${track.title} by ${track.artist}` : track.title;
    ui.title.textContent = track.title;
    ui.artist.textContent = track.artist;
    ui.hud.title = label;
    ui.hud.setAttribute('aria-label', `${track.playing ? 'Now playing' : 'Paused'}: ${label}`);
    ui.hud.setAttribute('aria-expanded', String(!collapsed));
    renderProgress();
    drawThumb(track.thumb).catch(() => {});
  }

  async function load() {
    if (!chrome.runtime?.id) return dispose();
    const saved = await chrome.storage.local.get({ ...state, enabled: true, track: null, progress: null });
    if (disposed) return;
    Object.assign(state, saved);
    render();
  }

  function onStorage(changes, area) {
    if (area !== 'local') return;
    if (changes.enabled || changes.track || changes.collapsed) return load();
    if (changes.progress) {
      state.progress = changes.progress.newValue ?? null;
      renderProgress();
    }
  }

  // The Back button can restore a page that slept through a toggle.
  function onPageShow(event) {
    if (event.persisted) load();
  }

  let disposed = false;
  function dispose() {
    disposed = true;
    stopWatching();
    clearInterval(beat);
    clearInterval(frameTimer);
    removeEventListener('resize', onResize);
    removeEventListener('scroll', watchVideo);
    for (const name of VIDEO_EVENTS) document.removeEventListener(name, watchVideo, true);
    removeEventListener('pageshow', onPageShow);
    document.removeEventListener('DOMContentLoaded', onReady);
    removeEventListener('load', onReady);
    try {
      chrome.storage.onChanged.removeListener(onStorage);
      chrome.runtime.onMessage.removeListener(onMessage);
    } catch { /* The extension was reloaded and its APIs are gone. */ }
    erase();
  }

  // Theming starts as the page appears, then again once it has finished.
  function onReady() {
    if (!ui) return;
    AGPage.scan();
    drawScene();
  }
  document.addEventListener('DOMContentLoaded', onReady);
  addEventListener('load', onReady);
  addEventListener('resize', onResize);
  addEventListener('scroll', watchVideo, { passive: true });
  for (const name of VIDEO_EVENTS) document.addEventListener(name, watchVideo, true);

  globalThis.__afterglow = { isAlive: () => !disposed && Boolean(chrome.runtime?.id) };
  addEventListener('pageshow', onPageShow);
  chrome.runtime.onMessage.addListener(onMessage);
  chrome.storage.onChanged.addListener(onStorage);
  load();
})();
AFTERGLOW_FILE

cat > content.css <<'AFTERGLOW_FILE'
/* Page-level styling. It only applies while content.js has set
   data-afterglow on <html>, so removing that one attribute undoes all of it.
   The wash, neon frame and HUD live in a shadow root inside content.js. */

/* The host adds no box and no stacking context, so the scene canvas can sit
   behind the page and the art and card above it. */
#afterglow-root { all: initial !important; display: contents !important; }
@media print { #afterglow-root { display: none !important; } }

/* The scene shows wherever the page has nothing painted on top of it. */
html[data-afterglow] { background: var(--afterglow-bg) !important; }
html[data-afterglow] > body { background: transparent !important; }
html[data-afterglow="dark"] { color-scheme: dark !important; }
html[data-afterglow="light"] { color-scheme: light !important; }

/* Videos keep black around the picture, never the theme color. */
html[data-afterglow] video:not([loop]) { background-color: #000 !important; }

/* ---- cursor ---- */
html[data-afterglow] { cursor: var(--afterglow-arrow) !important; }
html[data-afterglow] :is(a[href], button, summary, select, label[for], [role="button"], [role="link"], [role="tab"], [role="menuitem"], input:is([type="button"], [type="submit"], [type="reset"], [type="checkbox"], [type="radio"])):not(:disabled) {
  cursor: var(--afterglow-pointer) !important;
}
html[data-afterglow] :is(textarea, [contenteditable="true"], [role="textbox"], input:not([type]), input:is([type="text"], [type="search"], [type="email"], [type="password"], [type="url"], [type="tel"], [type="number"])):not(:disabled) {
  cursor: var(--afterglow-text) !important;
}

/* ---- scrollbars and selection ---- */
html[data-afterglow] {
  scrollbar-color: var(--afterglow-primary) color-mix(in srgb, var(--afterglow-secondary) 30%, #14121a);
}
/* scrollbar-color is inherited. Resetting it here stops sites that hide the
   scrollbars of inner panels from having them reappear. */
html[data-afterglow] > body { scrollbar-color: auto; }
html[data-afterglow] ::-webkit-scrollbar-thumb {
  background: linear-gradient(var(--afterglow-primary), var(--afterglow-secondary)) !important;
  border-radius: 8px !important;
}
html[data-afterglow]::selection,
html[data-afterglow] ::selection {
  background-color: var(--ag-btn) !important;
  color: var(--ag-btnText) !important;
}

/* Marked and linked-to words wear the theme too. */
html[data-afterglow] mark,
html[data-afterglow] ::target-text { background-color: var(--ag-btn) !important; color: var(--ag-btnText) !important; }

/* ---- controls ---- */
html[data-afterglow] {
  accent-color: var(--afterglow-primary);
  caret-color: var(--afterglow-primary);
}
html[data-afterglow] :is(button, select, textarea, [role="button"], input:not([type="checkbox"], [type="radio"], [type="range"], [type="hidden"])) {
  border-radius: 14px !important;
}
html[data-afterglow] :is(a, button, input, select, textarea, [tabindex]):focus-visible {
  outline: 3px solid var(--afterglow-secondary) !important;
  outline-offset: 2px !important;
}

/* A new song sweeps across the page in a circle. */
html[data-ag-wipe]::view-transition { pointer-events: none; }
html[data-ag-wipe]::view-transition-old(root) { animation: none; mix-blend-mode: normal; }
html[data-ag-wipe]::view-transition-new(root) { animation: ag-wipe 1.1s cubic-bezier(.65, 0, .25, 1) both; mix-blend-mode: normal; }
@keyframes ag-wipe {
  from { clip-path: circle(0 at var(--ag-x) var(--ag-y)); }
  to { clip-path: circle(150vmax at var(--ag-x) var(--ag-y)); }
}
AFTERGLOW_FILE

cat > newtab.html <<'AFTERGLOW_FILE'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>New Tab</title>
<style>
  * { box-sizing: border-box; margin: 0; }
  [hidden] { display: none !important; }
</style>

<!-- OFF: a plain search page that follows the light or dark system setting. -->
<style id="plain">
  :root { color-scheme: light dark; }
  body { height: 100vh; background: Canvas; font: 16px/1.4 -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; }
  main { height: 100%; display: grid; place-items: center; padding: 0 24px 16vh; }
  header { width: min(560px, 100%); }
  input {
    width: 100%; height: 48px; padding: 0 22px; border-radius: 24px; font: inherit;
    color: CanvasText; background: Canvas; border: 1px solid light-dark(#c9ccd1, #55585e);
  }
  input::placeholder { color: light-dark(#5f6368, #a5a9b0); }
  input:focus { outline: 2px solid light-dark(#1a66d6, #8ab4f8); outline-offset: -1px; }
</style>

<!-- ON: newtab.js enables this sheet and unhides the scene. -->
<style id="themed" media="not all">
  body { height: 100vh; overflow: hidden; background: var(--bg, #121212) var(--first, none) center / cover; color: var(--text, #fff); font: 500 16px/1.4 "Avenir Next", -apple-system, sans-serif; -webkit-font-smoothing: antialiased; }
  ::selection { background: var(--btn); color: var(--btnText); }
  .arriving :is(header, .clock, .date, .stage, .record, #corner, #shortcuts) { opacity: 0; }
  main { position: relative; height: 100%; }
  canvas#scene { position: fixed; inset: 0; width: 100vw; height: 100vh; pointer-events: none; }
  header { position: absolute; z-index: 3; top: 3.6vh; left: 50%; translate: -50%; width: min(540px, 56vw); }
  .clock { position: fixed; top: calc(3.6vh + 8px); left: 3vw; font-size: 26px; line-height: 30px; font-variant-numeric: tabular-nums; white-space: nowrap; }
  .clock small { margin-left: .3em; font-size: .55em; }
  .date { position: fixed; top: calc(3.6vh + 40px); left: 3vw; font-size: 14px; color: var(--muted); }
  input { width: 100%; height: 48px; padding: 0 22px; border: 0; border-radius: 24px; font: inherit; color: var(--text); caret-color: var(--text); background: var(--field); box-shadow: 0 0 0 2px var(--line); }
  input::placeholder { color: var(--muted); }
  input:focus { outline: none; box-shadow: 0 0 0 3px var(--btn); }

  .stage { position: absolute; z-index: 2; left: 5vw; top: 18vh; bottom: 22vh; width: 44vw; display: flex; flex-direction: column; justify-content: center; }
  /* A soft pool behind the words keeps them readable over the art. */
  .stage::before { content: ""; position: absolute; z-index: -1; inset: -6vh -6vw; background: radial-gradient(closest-side, var(--bg) 35%, transparent); opacity: .82; }
  .song { font-family: var(--font); font-weight: 800; line-height: 1; letter-spacing: -.01em; color: var(--head); overflow-wrap: anywhere; }
  .song span { display: inline-block; white-space: nowrap; }
  .song i { display: inline-block; font-style: normal; animation: rise .8s cubic-bezier(.16, 1, .3, 1) both, bob 3.2s ease-in-out infinite alternate; animation-delay: calc(var(--i) * 28ms), calc(var(--i) * -310ms); }
  @keyframes rise { from { transform: translateY(.7em) rotate(9deg) scale(.6); opacity: 0; } }
  @keyframes bob { from { translate: 0 .022em; } to { translate: 0 -.032em; } }
  .artist { margin-top: .6em; font-family: var(--font); font-size: clamp(18px, 2.4vw, 38px); line-height: 1.2; display: -webkit-box; -webkit-box-orient: vertical; -webkit-line-clamp: 3; overflow: hidden; }
  .controls { display: flex; gap: 14px; margin-top: 18px; }
  .controls[hidden] { display: none; }
  .controls button { display: grid; place-items: center; width: 50px; height: 50px; border: 0; border-radius: 50%; cursor: pointer; color: var(--btnText); background: var(--btn); box-shadow: 0 0 0 3px var(--field), 0 6px 18px rgb(0 0 0 / .3); transition: transform .2s; }
  .controls button:hover { transform: scale(1.1); }
  .controls button:focus-visible { outline: 3px solid var(--text); outline-offset: 4px; }
  .controls svg { fill: currentColor; stroke: none; }
  .time { display: flex; align-items: center; gap: 12px; width: min(420px, 100%); margin-top: 22px; font-variant-numeric: tabular-nums; }
  .rail { flex: 1; height: 5px; border-radius: 3px; overflow: hidden; background: var(--line); }
  .rail i { display: block; height: 100%; background: var(--btn); transform-origin: left; transform: scaleX(0); }
  .record:focus-visible { outline: 3px solid var(--text); outline-offset: 4px; }

  .record { all: unset; position: absolute; z-index: 2; right: 8vw; top: 18vh; width: min(58vh, 38vw); aspect-ratio: 1; cursor: pointer; animation: hover 6s ease-in-out infinite alternate; }
  .record:disabled { cursor: default; }
  @keyframes hover { from { transform: translateY(-1vh) rotate(-2deg); } to { transform: translateY(1.4vh) rotate(1.5deg); } }
  .platter { position: absolute; top: 4%; right: -24%; width: 92%; aspect-ratio: 1; border-radius: 50%; animation: spin 7s linear infinite; background: conic-gradient(from 20deg, transparent 0 7%, rgb(255 255 255 / .22) 12%, transparent 18% 50%, rgb(255 255 255 / .22) 61%, transparent 67%), repeating-radial-gradient(circle, #1a191f 0 2px, #09080c 2px 5px); }
  .platter::after { content: ""; position: absolute; inset: 38%; border-radius: 50%; background: var(--btn); }
  .label { position: absolute; z-index: 1; inset: 0; border-radius: 16px; overflow: hidden; background: linear-gradient(135deg, var(--btn), var(--line)); box-shadow: 0 0 0 6px var(--field), 0 4vh 10vh rgb(0 0 0 / .4); }
  .label img { width: 100%; height: 100%; object-fit: cover; display: block; }
  @keyframes spin { to { transform: rotate(1turn); } }

  /* A new song sweeps across the page in a circle. */
  html[data-ag-wipe]::view-transition { pointer-events: none; }
  html[data-ag-wipe]::view-transition-old(root) { animation: none; mix-blend-mode: normal; }
  html[data-ag-wipe]::view-transition-new(root) { animation: ag-wipe 1.1s cubic-bezier(.65, 0, .25, 1) both; mix-blend-mode: normal; }
  @keyframes ag-wipe {
    from { clip-path: circle(0 at var(--ag-x) var(--ag-y)); }
    to { clip-path: circle(150vmax at var(--ag-x) var(--ag-y)); }
  }
  body:not(.playing) .platter { animation-play-state: paused; }

  /* ---- shortcut circles ---- */
  #shortcuts { position: fixed; z-index: 4; left: 50%; bottom: 2.6vh; translate: -50%; display: flex; gap: 18px; max-width: 96vw; }
  .shortcut { position: relative; width: 66px; text-align: center; }
  .shortcut a, .shortcut > button:not(.remove) {
    display: grid; place-items: center; width: 56px; height: 56px; margin: 0 auto; border: 0; border-radius: 50%; cursor: pointer;
    font: 700 23px/1 "Avenir Next", sans-serif; text-decoration: none; background: var(--c); color: var(--ink);
    box-shadow: 0 0 0 3px var(--field), 0 6px 18px rgb(0 0 0 / .35); transition: transform .2s, background-color .8s, color .8s;
  }
  .shortcut:nth-child(4n+1) { --c: var(--btn); --ink: var(--btnText); }
  .shortcut:nth-child(4n+2) { --c: var(--c1); --ink: #14101c; }
  .shortcut:nth-child(4n+3) { --c: var(--c2); --ink: #14101c; }
  .shortcut:nth-child(4n+4) { --c: var(--c3); --ink: #14101c; }
  .shortcut a:hover, .shortcut > button:not(.remove):hover { transform: translateY(-5px) scale(1.08); }
  .shortcut a:focus-visible, .shortcut > button:not(.remove):focus-visible, .remove:focus-visible { outline: 3px solid var(--text); outline-offset: 4px; }
  .shortcut span { display: block; margin-top: 7px; padding: 1px 6px; border-radius: 9px; font-size: 12px; color: var(--text); background: var(--field); overflow: hidden; white-space: nowrap; text-overflow: ellipsis; }
  .remove { position: absolute; top: -9px; right: -6px; pointer-events: none; width: 22px; height: 22px; padding: 0; border: 0; border-radius: 50%; font: 700 14px/22px sans-serif; color: var(--text); background: var(--field); box-shadow: 0 0 0 1px var(--line); cursor: pointer; opacity: 0; }
  .shortcut:hover .remove, .remove:focus-visible { opacity: 1; pointer-events: auto; }
  dialog { margin: auto; width: min(360px, 92vw); padding: 22px; border: 0; border-radius: 22px; color: var(--text); background: var(--bg); box-shadow: 0 0 0 2px var(--line), 0 24px 70px rgb(0 0 0 / .5); }
  dialog::backdrop { background: rgb(0 0 0 / .45); }
  dialog h2 { font-size: 19px; margin-bottom: 14px; }
  dialog label { display: block; margin-bottom: 12px; font-size: 13px; }
  dialog input { margin-top: 5px; height: 42px; }
  .problem { min-height: 20px; font-size: 13px; }
  .choices { display: flex; justify-content: flex-end; gap: 10px; }
  .choices button { height: 38px; padding: 0 18px; border: 0; border-radius: 19px; font: 600 14px "Avenir Next", sans-serif; cursor: pointer; color: var(--text); background: var(--field); }
  .choices button[type="submit"] { color: var(--btnText); background: var(--btn); }

  /* ---- new tab buttons ---- */
  svg { width: 22px; height: 22px; fill: none; stroke: currentColor; stroke-width: 1.8; stroke-linecap: round; stroke-linejoin: round; }
  svg .dot { fill: currentColor; stroke: none; }
  #corner { position: fixed; z-index: 4; top: 3.6vh; right: 2.4vw; display: flex; gap: 12px; }
  .pill {
    display: flex; align-items: center; justify-content: center; gap: 8px; height: 48px; min-width: 48px; padding: 0 16px; border: 0; cursor: pointer;
    border-radius: 18px 6px; font: 600 14px "Avenir Next", sans-serif; text-decoration: none; background: var(--c); color: var(--ink);
    box-shadow: 4px 4px 0 var(--field), 0 8px 20px rgb(0 0 0 / .3); transition: transform .2s, border-radius .25s, box-shadow .2s, background-color .8s, color .8s;
  }
  .pill:hover { transform: translate(-2px, -3px) rotate(-3deg); border-radius: 6px 18px; box-shadow: 7px 8px 0 var(--field), 0 12px 26px rgb(0 0 0 / .35); }
  .pill:nth-child(1) { --c: var(--c1); --ink: #14101c; }
  .pill:nth-child(2) { --c: var(--c2); --ink: #14101c; }
  .pill:nth-child(3) { --c: var(--btn); --ink: var(--btnText); }
  #query { padding-right: 108px; }
  .tools { position: absolute; top: 5px; right: 6px; display: flex; gap: 6px; }
  .tool { display: grid; place-items: center; width: 40px; height: 38px; border-radius: 14px 6px; background: var(--c); color: var(--ink); transition: transform .25s, background-color .8s, color .8s; }
  .tool:hover { transform: scale(1.12) rotate(8deg); }
  .tool:nth-child(1) { --c: var(--btn); --ink: var(--btnText); }
  .tool:nth-child(2) { --c: var(--c1); --ink: #14101c; }
  .pill:focus-visible, .tool:focus-visible, .app:focus-visible { outline: 3px solid var(--text); outline-offset: 4px; }
  #apps { position: fixed; inset: calc(3.6vh + 64px) 2.4vw auto auto; margin: 0; padding: 20px; border: 0; border-radius: 28px; color: var(--text); background: var(--bg); box-shadow: 0 0 0 2px var(--line), 0 24px 60px rgb(0 0 0 / .45); }
  #apps:popover-open { display: grid; grid-template-columns: repeat(3, 84px); gap: 14px 8px; animation: pop .25s ease-out; }
  @keyframes pop { from { transform: scale(.85) translateY(-12px); opacity: 0; } }
  .app { display: flex; flex-direction: column; align-items: center; gap: 6px; font-size: 12px; color: var(--text); text-decoration: none; border-radius: 14px; }
  .app i { display: grid; place-items: center; width: 62px; height: 58px; clip-path: polygon(25% 0, 75% 0, 100% 50%, 75% 100%, 25% 100%, 0 50%); background: var(--c); color: var(--ink); transition: transform .3s, background-color .8s, color .8s; }
  .app:hover i { transform: rotate(60deg); }
  .app:hover svg { transform: rotate(-60deg); }
  .app svg { width: 26px; height: 26px; transition: transform .3s; }
  .app:nth-child(4n+1) { --c: var(--btn); --ink: var(--btnText); }
  .app:nth-child(4n+2) { --c: var(--c1); --ink: #14101c; }
  .app:nth-child(4n+3) { --c: var(--c2); --ink: #14101c; }
  .app:nth-child(4n+4) { --c: var(--text); --ink: var(--bg); }
  @media (max-width: 1180px) { .pill span { display: none; } .pill { padding: 0; width: 46px; } header { left: 44%; width: min(480px, 46vw); } }

  @media (max-width: 860px) { .stage { width: auto; right: 24px; } .record { opacity: .5; } .clock, .date { display: none; } }
  @media (prefers-reduced-motion: reduce) { .song i, .platter, .record { animation: none; } }
</style>
<script src="newtab-first.js"></script>
</head>
<body>
  <canvas id="scene" data-scene hidden aria-hidden="true"></canvas>

  <main>
    <time class="clock" data-scene hidden id="clock"></time>
    <p class="date" data-scene hidden id="date"></p>
    <header>
      <form id="search" role="search">
        <input id="query" type="text" aria-label="Search or type a URL" placeholder="Search or type a URL" autocomplete="off" spellcheck="false">
        <span class="tools" data-scene hidden><a class="tool" href="https://www.google.com/search?udm=50" aria-label="AI Mode" title="AI Mode"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M11 3q1.2 6.800 8 8-6.800 1.200-8 8-1.200-6.800-8-8 6.800-1.200 8-8zM18.500 15.500v5M16 18h5"/></svg></a><a class="tool" href="https://lens.google.com/" aria-label="Search by image with Google Lens" title="Google Lens"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 8V6.500A2.500 2.500 0 0 1 6.500 4H8M16 4h1.500A2.500 2.500 0 0 1 20 6.500V8M20 16v1.500a2.500 2.500 0 0 1-2.500 2.500H16M8 20H6.500A2.500 2.500 0 0 1 4 17.500V16"/><circle cx="12" cy="12" r="3.500"/></svg></a></span>
      </form>
    </header>
    <section class="stage" id="stage" data-scene hidden>
      <h1 class="song" id="song"></h1>
      <p class="artist" id="artist"></p>
      <div class="time" id="time" hidden><span id="elapsed"></span><span class="rail"><i id="fill"></i></span><span id="total"></span></div>
      <div class="controls" id="controls" hidden>
        <button type="button" data-press="previous" aria-label="Previous song"><svg viewBox="0 0 24 24"><path d="M6 5h2.5v14H6zM19 5v14l-9.5-7z"/></svg></button>
        <button type="button" data-press="playpause" aria-label="Play or pause"><svg viewBox="0 0 24 24"><path id="toggle-icon" d="M6.5 5h4v14h-4zM13.5 5h4v14h-4z"/></svg></button>
        <button type="button" data-press="next" aria-label="Next song"><svg viewBox="0 0 24 24"><path d="M15.5 5H18v14h-2.5zM5 5l9.5 7L5 19z"/></svg></button>
      </div>
    </section>
    <button class="record" id="record" type="button" data-scene hidden>
      <span class="platter"></span><span class="label"><img id="cover" alt="" hidden></span>
    </button>
    <nav id="corner" data-scene hidden aria-label="Google">
      <a class="pill" href="https://mail.google.com/" title="Gmail"><svg viewBox="0 0 24 24" aria-hidden="true"><rect x="3" y="5.5" width="18" height="13" rx="2.5"/><path d="M4 7l8 6 8-6"/></svg><span>Gmail</span></a>
      <a class="pill" href="https://images.google.com/" title="Images"><svg viewBox="0 0 24 24" aria-hidden="true"><rect x="3" y="4" width="18" height="16" rx="3"/><circle cx="9" cy="9.5" r="1.8"/><path d="M4 18l5.5-5 4 3.5L17 13l3.5 3.5"/></svg><span>Images</span></a>
      <button class="pill" type="button" popovertarget="apps" title="Google apps" aria-label="Google apps"><svg viewBox="0 0 24 24" aria-hidden="true"><circle class="dot" cx="5" cy="5" r="2"/><circle class="dot" cx="12" cy="5" r="2"/><circle class="dot" cx="19" cy="5" r="2"/><circle class="dot" cx="5" cy="12" r="2"/><circle class="dot" cx="12" cy="12" r="2"/><circle class="dot" cx="19" cy="12" r="2"/><circle class="dot" cx="5" cy="19" r="2"/><circle class="dot" cx="12" cy="19" r="2"/><circle class="dot" cx="19" cy="19" r="2"/></svg></button>
    </nav>
    <div id="apps" popover aria-label="Google apps">
      <a class="app" href="https://www.youtube.com/"><i><svg viewBox="0 0 24 24" aria-hidden="true"><rect x="3" y="6" width="18" height="12" rx="4"/><path d="M10.500 9.500l4 2.500-4 2.500z"/></svg></i>YouTube</a>
      <a class="app" href="https://mail.google.com/"><i><svg viewBox="0 0 24 24" aria-hidden="true"><rect x="3" y="5.5" width="18" height="13" rx="2.5"/><path d="M4 7l8 6 8-6"/></svg></i>Gmail</a>
      <a class="app" href="https://drive.google.com/"><i><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M9 4h6l6 10.500-3 5H6l-3-5zM9 4l6.500 11M15 4L8 16M3.500 14.500H21"/></svg></i>Drive</a>
      <a class="app" href="https://docs.google.com/document/"><i><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 3h8l4 4v14H6zM14 3v4h4M9 12h6M9 16h6"/></svg></i>Docs</a>
      <a class="app" href="https://maps.google.com/"><i><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 21s-6.500-6-6.500-11a6.500 6.500 0 0 1 13 0c0 5-6.500 11-6.500 11z"/><circle cx="12" cy="10" r="2.300"/></svg></i>Maps</a>
      <a class="app" href="https://calendar.google.com/"><i><svg viewBox="0 0 24 24" aria-hidden="true"><rect x="4" y="5" width="16" height="15" rx="3"/><path d="M4 10h16M8 3v4M16 3v4"/></svg></i>Calendar</a>
      <a class="app" href="https://photos.google.com/"><i><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 12V4a4 4 0 0 1 0 8zM12 12h8a4 4 0 0 1-8 0zM12 12v8a4 4 0 0 1 0-8zM12 12H4a4 4 0 0 1 8 0z"/></svg></i>Photos</a>
      <a class="app" href="https://translate.google.com/"><i><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M3 5h9M7.500 3v2M10 5c-.800 4-3.500 6.500-6.500 8M5.500 8.500c1.500 2.500 3.500 4 5.500 4.500M12 21l4.500-11L21 21M13.700 17.500h5.600"/></svg></i>Translate</a>
      <a class="app" href="https://news.google.com/"><i><svg viewBox="0 0 24 24" aria-hidden="true"><rect x="3" y="5" width="18" height="14" rx="2.500"/><path d="M7 9h5v4H7zM15 9h2.500M15 13h2.500M7 16h10.500"/></svg></i>News</a>
    </div>
    <nav id="shortcuts" data-scene hidden aria-label="Shortcuts"></nav>
  </main>

  <dialog id="adder" aria-labelledby="adder-title">
    <form id="add-form" novalidate>
      <h2 id="adder-title">Add a shortcut</h2>
      <label>Web address<input id="add-url" type="text" placeholder="youtube.com" autocomplete="off" spellcheck="false"></label>
      <label>Name (optional)<input id="add-name" type="text" maxlength="30" autocomplete="off"></label>
      <p class="problem" id="add-problem" role="alert"></p>
      <div class="choices"><button type="button" id="add-cancel">Cancel</button><button type="submit">Add</button></div>
    </form>
  </dialog>
  <script src="art.js"></script>
  <script src="newtab.js"></script>
</body>
</html>
AFTERGLOW_FILE

cat > newtab-first.js <<'AFTERGLOW_FILE'
// Runs before the first paint, so a new tab opens already wearing the current
// song's colors and scene instead of a plain placeholder.
(() => {
  if (localStorage.enabled === 'false') return;
  let look = null;
  try { look = JSON.parse(localStorage.look || 'null'); } catch { return; }
  if (!look) return;
  const root = document.documentElement.style;
  for (const [name, value] of Object.entries(look)) root.setProperty(`--${name}`, value);
  if (localStorage.first) root.setProperty('--first', `url("${localStorage.first}")`);
  document.getElementById('plain').media = 'not all';
  document.getElementById('themed').media = 'all';
  // Only the scene at first. newtab.js brings the contents in over it.
  document.documentElement.classList.add('arriving');
  setTimeout(() => document.documentElement.classList.remove('arriving'), 1500);
})();
AFTERGLOW_FILE

cat > newtab.js <<'AFTERGLOW_FILE'
// Afterglow new tab page: clock, search, and the scene colored by the track.

const $ = (id) => document.getElementById(id);
// The last state is mirrored in localStorage, which can be read before the
// first paint, so the page never flashes the wrong look.
const state = { enabled: localStorage.enabled !== 'false', track: null, bridge: '', progress: null };

// --------------------------------------------------------------------- clock

function tick() {
  const now = new Date();
  const parts = new Intl.DateTimeFormat(undefined, { hour: 'numeric', minute: '2-digit' }).formatToParts(now);
  const period = parts.find((part) => part.type === 'dayPeriod')?.value;
  const digits = parts
    .filter((part) => part.type !== 'dayPeriod')
    .map((part) => part.value).join('').trim();

  $('clock').textContent = digits;
  if (period) {
    const small = document.createElement('small');
    small.textContent = period;
    $('clock').append(small);
  }
  $('clock').dateTime = now.toTimeString().slice(0, 5);
  $('date').textContent = now.toLocaleDateString(undefined, { weekday: 'long', month: 'long', day: 'numeric' });
  setTimeout(tick, 60000 - (Date.now() % 60000) + 20);
}

// -------------------------------------------------------------------- search

const LOOKS_LIKE_URL = /^(localhost|(\d{1,3}\.){3}\d{1,3}|([\w-]+\.)+(com|org|net|io|dev|app|co|edu|gov|ai|me|tv|fm|uk|us|ca|de|fr|jp|cn|au|eu|in|info|xyz))(:\d+)?([/?#]\S*)?$/i;

$('search').addEventListener('submit', (event) => {
  event.preventDefault();
  const query = $('query').value.trim();
  if (!query) return;
  if (/^https?:\/\/\S+$/i.test(query)) {
    location.href = query;
  } else if (LOOKS_LIKE_URL.test(query)) {
    const local = /^(localhost|[\d.]+)([:/?#]|$)/i.test(query);
    location.href = (local ? 'http://' : 'https://') + query;
  } else {
    // Uses whichever search engine is set as Chrome's default.
    chrome.search.query({ text: query, disposition: 'CURRENT_TAB' });
  }
});

// --------------------------------------------------------------- now playing

$('record').addEventListener('click', async () => {
  if (typeof state.track?.source !== 'number') return;
  const tab = await chrome.tabs.update(state.track.source, { active: true }).catch(() => null);
  if (tab) chrome.windows.update(tab.windowId, { focused: true });
});

$('cover').addEventListener('error', () => {
  const thumb = state.track?.thumb;
  if (thumb && $('cover').src !== thumb) $('cover').src = thumb;
  else $('cover').hidden = true;
});

function setCover(track) {
  // Use the full-size cover, and the saved thumbnail if it will not load.
  const source = track.thumb && /^https?:/.test(track.art) ? track.art : track.thumb;
  $('cover').hidden = !source;
  if (source && $('cover').dataset.source !== source) {
    $('cover').dataset.source = source;
    $('cover').src = source;
  }
}

// ------------------------------------------------------------- kinetic title

// ----------------------------------------------------------------- shortcuts

const MOST = 10;
let shortcuts = [];

const make = (tag, className, text) => {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text) node.textContent = text;
  return node;
};

function drawShortcuts() {
  const items = shortcuts.map(({ name, url }, i) => {
    const link = make('a', '', [...name][0].toUpperCase());
    link.href = url;
    link.setAttribute('aria-label', name);
    link.title = url;
    const remove = make('button', 'remove', '×');
    remove.type = 'button';
    remove.setAttribute('aria-label', `Remove ${name}`);
    remove.addEventListener('click', () => saveShortcuts(shortcuts.filter((_, at) => at !== i)));
    const item = make('div', 'shortcut');
    item.append(link, remove, make('span', '', name));
    return item;
  });
  if (shortcuts.length < MOST) {
    const add = make('button', '', '+');
    add.type = 'button';
    add.id = 'add';
    add.setAttribute('aria-label', 'Add a shortcut');
    add.addEventListener('click', () => {
      $('add-form').reset();
      $('add-problem').textContent = '';
      $('adder').showModal();
    });
    const item = make('div', 'shortcut');
    item.append(add, make('span', '', 'Add'));
    items.push(item);
  }
  $('shortcuts').replaceChildren(...items);
}

function saveShortcuts(next) {
  shortcuts = next;
  drawShortcuts();
  return chrome.storage.local.set({ shortcuts });
}

// Only ordinary web addresses are accepted.
function webAddress(text) {
  const typed = text.trim();
  if (!typed || /\s/.test(typed)) return null;
  try {
    const url = new URL(/^[a-z][a-z0-9+.-]*:(?!\d)/i.test(typed) ? typed : `${/^(localhost|[\d.]+)([:/?#]|$)/i.test(typed) ? 'http' : 'https'}://${typed}`);
    const real = url.hostname.includes('.') || url.hostname === 'localhost';
    return /^https?:$/.test(url.protocol) && real ? url : null;
  } catch {
    return null;
  }
}

$('add-cancel').addEventListener('click', () => $('adder').close());
$('add-form').addEventListener('submit', (event) => {
  event.preventDefault();
  const url = webAddress($('add-url').value);
  if (!url) {
    $('add-problem').textContent = 'Enter a web address, such as youtube.com.';
    return;
  }
  const name = $('add-name').value.trim() || url.hostname.replace(/^www\./, '');
  saveShortcuts([...shortcuts, { name, url: url.href }].slice(0, MOST));
  $('adder').close();
});

chrome.storage.local.get({ shortcuts: [] }).then((saved) => { shortcuts = saved.shortcuts; drawShortcuts(); });
chrome.storage.onChanged.addListener((changes, area) => {
  if (area !== 'local' || !changes.shortcuts) return;
  shortcuts = changes.shortcuts.newValue || [];
  drawShortcuts();
});

// ---------------------------------------------------------------- the scene

const IDLE = { primary: '#a78bfa', secondary: '#60a5fa' };
const still = matchMedia('(prefers-reduced-motion: reduce)').matches;
let theme = null;

// A small picture of the scene, shown while the next new tab is loading.
function keepFirstFrame() {
  if (!state.enabled || !theme) return;
  drawScene();
  const scene = $('scene');
  const small = document.createElement('canvas');
  small.width = 640;
  small.height = Math.max(1, Math.round(640 * scene.height / scene.width));
  const c = small.getContext('2d');
  c.fillStyle = theme.bg;
  c.fillRect(0, 0, small.width, small.height);
  c.drawImage(scene, 0, 0, small.width, small.height);
  try { localStorage.first = small.toDataURL('image/jpeg', .7); } catch { localStorage.removeItem('first'); }
}

function drawScene() {
  if (!state.enabled || !theme) return;
  const canvas = $('scene');
  if (canvas.width !== innerWidth || canvas.height !== innerHeight) {
    canvas.width = innerWidth;
    canvas.height = innerHeight;
  }
  AG.backdrop(canvas.getContext('2d'), canvas.width, canvas.height, still ? 3 : performance.now() / 1000, theme, 'tab');
}
setInterval(() => { if (!still && !document.hidden) drawScene(); }, 40);
addEventListener('resize', drawScene);

// Letters are animated one by one, except in scripts whose letters join up.
const SEPARATE_LETTERS = /^[\p{Script=Latin}\p{Script=Greek}\p{Script=Cyrillic}\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Hangul}\p{N}\p{P}\p{S}\p{Zs}\p{M}]+$/u;

function setTitle(title) {
  if ($('song').dataset.title === title) return;
  $('song').dataset.title = title;
  $('song').setAttribute('aria-label', title);
  const split = SEPARATE_LETTERS.test(title)
    ? (word) => [...new Intl.Segmenter().segment(word)].map((part) => part.segment)
    : (word) => [word];
  let index = 0;
  $('song').replaceChildren(...title.split(/\s+/).filter(Boolean).flatMap((text) => {
    const word = document.createElement('span');
    word.setAttribute('aria-hidden', 'true');
    // Very long words may break, and short ones stay in one piece.
    if (text.length > 14) word.style.whiteSpace = 'normal';
    for (const letter of split(text)) {
      const glyph = document.createElement('i');
      glyph.textContent = letter;
      glyph.style.setProperty('--i', index++);
      word.append(glyph);
    }
    return [word, ' '];
  }));
  fitTitle();
}

// Uses the largest size at which the title still fits its space.
function fitTitle() {
  const song = $('song');
  if (!state.enabled || !song.dataset.title) return;
  const room = innerHeight * 0.42;
  let low = 24;
  let high = Math.min(innerHeight * 0.36, innerWidth * 0.2);
  while (high - low > 2) {
    const size = (low + high) / 2;
    song.style.fontSize = `${size}px`;
    if (song.offsetHeight <= room && song.scrollWidth <= song.clientWidth) low = size;
    else high = size;
  }
  song.style.fontSize = `${low}px`;
}
addEventListener('resize', fitTitle);

for (const button of document.querySelectorAll('[data-press]')) {
  button.addEventListener('click', () => chrome.runtime.sendMessage({ type: 'control', action: button.dataset.press }).catch(() => {}));
}

// ------------------------------------------------------------------ progress

function clock(seconds) {
  const s = Math.floor(seconds);
  const pad = (n) => String(n).padStart(2, '0');
  return s < 3600 ? `${Math.floor(s / 60)}:${pad(s % 60)}`
    : `${Math.floor(s / 3600)}:${pad(Math.floor(s / 60) % 60)}:${pad(s % 60)}`;
}

function renderProgress() {
  const progress = state.enabled && state.track ? state.progress : null;
  $('time').hidden = !progress;
  if (!progress) return;
  const { position, duration, at, moving } = progress;
  const now = Math.min(duration, position + (moving ? (Date.now() - at) / 1000 : 0));
  $('elapsed').textContent = clock(now);
  $('total').textContent = clock(duration);
  $('fill').style.transform = `scaleX(${now / duration})`;
}
setInterval(renderProgress, 1000);

// -------------------------------------------------------------------- render

const IDLE_TEXT = {
  denied: 'macOS is blocking access to Spotify. Open System Settings, Privacy & Security, Automation, and turn on Spotify under Python.',
  waiting: 'Connecting to Spotify. If macOS asks for permission, click Allow.',
  missing: 'The Spotify bridge is not running, so only music in tabs is detected. Run setup.sh again to start it.'
};

let lastSong = null;

// A new song gets an entrance: a sweep, a burst and a spinning cover.
function render() {
  const track = state.enabled ? state.track : null;
  const song = track ? `${track.title}|${track.artist}` : '';
  const changed = Boolean(song && lastSong !== null && song !== lastSong);
  if (state.enabled) lastSong = song;
  else lastSong = null;
  if (!changed) return apply();
  const x = innerWidth * .72, y = innerHeight * .45; // Out of the cover.
  AG.transition(async () => {
    await AG.setCover(track.thumb || '').catch(() => {});
    apply();
    if (!state.enabled) return;
    AG.burst(document.body, x, y, theme);
    if (still) return;
    $('record').animate([{ scale: '.3', rotate: '-200deg', opacity: 0 }, { scale: '1.08', rotate: '8deg', opacity: 1 }, { scale: '1', rotate: '0deg' }],
      { duration: 1100, easing: 'cubic-bezier(.2,.8,.2,1)' });
    $('artist').animate([{ transform: 'translateX(-60px)', opacity: 0 }, { transform: 'none', opacity: 1 }],
      { duration: 700, delay: 350, easing: 'ease-out', fill: 'backwards' });
  }, x, y);
}

function apply() {
  const { enabled, bridge } = state;
  const track = enabled ? state.track : null;
  const style = document.documentElement.style;

  localStorage.enabled = enabled;
  $('plain').media = enabled ? 'not all' : 'all';
  $('themed').media = enabled ? 'all' : 'not all';
  for (const part of document.querySelectorAll('[data-scene]')) part.hidden = !enabled;

  document.body.classList.toggle('playing', Boolean(track?.playing));
  const scene = track?.scene || 'midnight';
  theme = enabled ? AG.theme(track || IDLE, scene) : null;
  for (const name of ['bg', 'field', 'text', 'muted', 'line', 'head', 'btn', 'btnText', 'font']) {
    if (theme) style.setProperty(`--${name}`, theme[name]);
    else style.removeProperty(`--${name}`);
  }
  style.colorScheme = theme ? (theme.dark ? 'dark' : 'light') : '';
  // The shortcut circles wear the cover's colors too.
  [1, 2, 3].forEach((i) => style.setProperty(`--c${i}`, theme ? theme.hud[i - 1] : ''));
  if (!enabled) {
    $('adder').close();
    if ($('apps').matches(':popover-open')) $('apps').hidePopover();
  }
  // Remembered for the next new tab's very first frame.
  if (theme) {
    const kept = ['bg', 'field', 'text', 'muted', 'line', 'head', 'btn', 'btnText', 'font'];
    localStorage.look = JSON.stringify(Object.fromEntries(kept.map((name) => [name, theme[name]])));
  } else {
    localStorage.removeItem('look');
    localStorage.removeItem('first');
    style.removeProperty('--first');
  }
  renderProgress();
  $('controls').hidden = !track;
  $('toggle-icon').setAttribute('d', track?.playing ? 'M6.5 5h4v14h-4zM13.5 5h4v14h-4z' : 'M7 4v16l13-8z');
  if (!enabled) return;

  const inTab = typeof track?.source === 'number';
  $('record').disabled = !inTab;
  $('record').title = inTab ? 'Go to the tab that is playing' : '';
  $('record').setAttribute('aria-label', inTab ? 'Go to the tab that is playing' : 'Album cover');
  setTitle(track ? track.title : 'Press play');
  $('artist').textContent = track
    ? track.artist
    : IDLE_TEXT[bridge] || 'Play a song in Spotify, and Chrome takes on its colors.';
  if (track) setCover(track);
  else $('cover').hidden = true;
  drawScene();
  AG.setCover(track?.thumb || '').then((ready) => ready && drawScene()).catch(() => {}).finally(keepFirstFrame);
  fitTitle();
}

let arrived = false;

async function load() {
  Object.assign(state, await chrome.storage.local.get({ enabled: true, track: null, bridge: '', progress: null }));
  // Have the cover ready, so the first picture is already the finished one.
  await AG.setCover((state.enabled && state.track?.thumb) || '').catch(() => {});
  render();
  if (arrived) return;
  arrived = true;
  arrive();
}

// The page opens on the song's scene, and its contents then fly into place.
function arrive() {
  document.documentElement.classList.remove('arriving');
  if (!state.enabled || still) return;
  const enter = (selector, from, delay) => {
    for (const node of document.querySelectorAll(selector)) {
      node.animate([{ opacity: 0, ...from }, { opacity: 1, translate: getComputedStyle(node).translate, scale: '1' }],
        { duration: 650, delay, easing: 'cubic-bezier(.2,.9,.25,1.15)', fill: 'backwards' });
    }
  };
  enter('header', { translate: '-50% -46px' }, 0);
  enter('.clock, .date', { translate: '-40px 0' }, 80);
  enter('#corner .pill', { translate: '0 -40px', scale: '.6' }, 120);
  enter('.stage', { translate: '-60px 0' }, 100);
  enter('#record', { translate: '90px 0', scale: '.7' }, 180);
  enter('#shortcuts .shortcut', { translate: '0 60px', scale: '.4' }, 320);
}

chrome.storage.onChanged.addListener((changes, area) => {
  if (area !== 'local') return;
  if (changes.enabled || changes.track || changes.bridge) return load();
  if (changes.progress) {
    state.progress = changes.progress.newValue ?? null;
    renderProgress();
  }
});

tick();
load();
AFTERGLOW_FILE

cat > remember.html <<'AFTERGLOW_FILE'
<!DOCTYPE html>
<meta charset="utf-8">
<script src="remember.js"></script>
AFTERGLOW_FILE

cat > remember.js <<'AFTERGLOW_FILE'
// Saves what a new tab should look like before anything else has loaded.
chrome.runtime.onMessage.addListener((message, _sender, respond) => {
  if (message?.type !== 'remember') return;
  localStorage.look = message.look;
  try { localStorage.first = message.first; } catch { localStorage.removeItem('first'); }
  respond(true);
});
AFTERGLOW_FILE

cat > spotify_bridge.py <<'AFTERGLOW_FILE'
#!/usr/bin/env python3
"""Afterglow bridge: tells the extension what the Spotify desktop app is playing.

Serves http://127.0.0.1:47823/now to this Mac only. A request waits until the
song changes (up to 20 seconds), so changes arrive without constant polling.
Spotify is only read while the extension is asking, and is never launched.

POST /control plays, pauses or skips in the Spotify app.
POST /frame repaints the three images of the companion Chrome theme.
"""
import base64
import json
import re
import struct
import subprocess
import sys
import threading
import time
import zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlparse

PORT = 47823
WAIT_SECONDS = 20
IDLE_SECONDS = 60
FRAME_DIR = Path(__file__).resolve().parent / "frame"
DEFAULT_FRAME = {
    "frame": ["#4a3392", "#8a2f62", "#25508f"],
    "toolbar": ["#5b43a8"],
    "tab": ["#2f2060"],
}

# One long-lived osascript process checks Spotify every second and prints a
# line of JSON whenever something changes.
WATCHER = r"""
ObjC.import('Foundation');
ObjC.import('unistd');
const out = $.NSFileHandle.fileHandleWithStandardOutput;
let last = '';
let lastSpot = null;
let misses = 0;
let spot = null;
function read() {
  spot = null;
  try {
    const app = Application('com.spotify.client');
    if (!app.running()) return { status: 'closed' };
    const player = app.playerState();
    if (player === 'stopped') return { status: 'closed' };
    const track = app.currentTrack;
    const found = {
      status: 'ok', playing: player === 'playing',
      title: track.name() || '', artist: track.artist() || '', art: track.artworkUrl() || '',
      duration: track.duration() / 1000
    };
    spot = { position: app.playerPosition(), at: Date.now() };
    misses = 0;
    return found;
  } catch (error) {
    if (error.errorNumber === -1743) return { status: 'denied' };
    return ++misses < 3 ? null : { status: 'closed' };
  }
}
// True when the song was seeked, rather than just playing on.
function jumped(playing) {
  if (!spot || !lastSpot) return spot !== lastSpot;
  const expected = lastSpot.position + (playing ? (spot.at - lastSpot.at) / 1000 : 0);
  return Math.abs(spot.position - expected) > 2;
}
while ($.getppid() !== 1) {
  const found = read();
  const line = JSON.stringify(found);
  if (found && (line !== last || jumped(found.playing))) {
    last = line;
    lastSpot = spot;
    const message = JSON.stringify(Object.assign({}, found, spot));
    out.writeData($(message + '\n').dataUsingEncoding($.NSUTF8StringEncoding));
  }
  delay(found && found.status === 'denied' ? 5 : 1);
}
"""

changed = threading.Condition()
state = {"status": "waiting", "version": int(time.time() * 1000)}
last_request = 0.0
watcher = None


def publish(update):
    global state
    with changed:
        state = {**update, "version": state["version"] + 1}
        changed.notify_all()


def is_idle():
    return time.monotonic() - last_request > IDLE_SECONDS


def watch_spotify():
    global watcher
    while True:
        with changed:
            changed.wait_for(lambda: last_request and not is_idle())
        watcher = subprocess.Popen(
            ["/usr/bin/osascript", "-l", "JavaScript", "-e", WATCHER],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        )
        for line in watcher.stdout:
            publish(json.loads(line))
        watcher.wait()
        publish({"status": "waiting"})
        time.sleep(1)


def stop_when_idle():
    while True:
        time.sleep(5)
        if watcher and watcher.poll() is None and is_idle():
            watcher.terminate()


def gradient_png(colors, width=2400, height=160):
    """Returns a PNG that fades from left to right through the hex colors."""
    stops = [bytes.fromhex(color[1:]) for color in colors]
    if len(stops) == 1:
        stops, width = stops * 2, 64
    row = bytearray([0])
    for x in range(width):
        place = x / (width - 1) * (len(stops) - 1)
        i = min(int(place), len(stops) - 2)
        row += bytes(
            round(a + (b - a) * (place - i)) for a, b in zip(stops[i], stops[i + 1])
        )

    def chunk(kind, data):
        checksum = zlib.crc32(kind + data)
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", checksum)

    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    pixels = zlib.compress(bytes(row) * height)
    return (
        b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
        + chunk(b"IDAT", pixels) + chunk(b"IEND", b"")
    )


def paint_frame(paint):
    """Saves the three theme images, sent as colors or as base64 PNG files."""
    images = {}
    for name in DEFAULT_FRAME:
        value = paint[name]
        if isinstance(value, str):
            image = base64.b64decode(value, validate=True)
            if not image.startswith(b"\x89PNG\r\n\x1a\n"):
                raise ValueError("Not a PNG image")
        else:
            if not 1 <= len(value) <= 4 or not all(
                re.fullmatch(r"#[0-9a-f]{6}", color) for color in value
            ):
                raise ValueError("Colors must look like #1a2b3c")
            image = gradient_png(value)
        images[name] = image
    for name, image in images.items():
        (FRAME_DIR / f"{name}.png").write_bytes(image)


# The only things the bridge will ever ask Spotify to do.
CONTROLS = {"playpause": "playpause", "next": "next track", "previous": "previous track"}


def press(command):
    subprocess.run(
        ["/usr/bin/osascript", "-e",
         f'if application id "com.spotify.client" is running then tell application id "com.spotify.client" to {command}'],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=10,
    )


class Handler(BaseHTTPRequestHandler):
    def is_allowed(self, path):
        # Turn away websites. The Host check also stops DNS rebinding.
        origin = self.headers.get("Origin", "")
        return (
            self.headers.get("Host") == f"127.0.0.1:{PORT}"
            and (not origin or origin.startswith("chrome-extension://"))
            and urlparse(self.path).path == path
        )

    def do_POST(self):
        size = int(self.headers.get("Content-Length") or 0)
        path = urlparse(self.path).path
        if (path not in ("/frame", "/control") or not self.is_allowed(path)
                or not self.headers.get("Origin") or not 0 < size <= 3_000_000):
            self.send_error(403)
            return
        try:
            body = json.loads(self.rfile.read(size))
            if path == "/control":
                press(CONTROLS[body["action"]])
            else:
                paint_frame(body)
        except (AttributeError, KeyError, TypeError, ValueError, subprocess.TimeoutExpired):
            self.send_error(400)
            return
        self.send_response(204)
        self.end_headers()

    def do_GET(self):
        global last_request
        if not self.is_allowed("/now"):
            self.send_error(403)
            return
        since = parse_qs(urlparse(self.path).query).get("since", [""])[0]
        with changed:
            last_request = time.monotonic()
            changed.notify_all()
            changed.wait_for(lambda: str(state["version"]) != since, WAIT_SECONDS)
            last_request = time.monotonic()
            body = json.dumps(state).encode()
        try:
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            pass  # Chrome closed while the request was waiting.

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    if "--paint" in sys.argv:  # setup.sh uses this to create the first images.
        paint_frame(DEFAULT_FRAME)
        sys.exit()
    server = ThreadingHTTPServer(("127.0.0.1", PORT), Handler)
    threading.Thread(target=watch_spotify, daemon=True).start()
    threading.Thread(target=stop_when_idle, daemon=True).start()
    server.serve_forever()
AFTERGLOW_FILE

cat > frame/manifest.json <<'AFTERGLOW_FILE'
{
  "manifest_version": 3,
  "name": "Afterglow Frame",
  "version": "3.0.0",
  "description": "Companion theme. Afterglow repaints these images to match the song.",
  "theme": {
    "images": {
      "theme_frame": "frame.png",
      "theme_toolbar": "toolbar.png",
      "theme_tab_background": "tab.png"
    },
    "colors": {
      "frame": [24, 20, 34],
      "tab_text": [255, 255, 255],
      "tab_background_text": [236, 234, 244],
      "bookmark_text": [255, 255, 255],
      "toolbar_button_icon": [255, 255, 255],
      "ntp_background": [18, 18, 18],
      "ntp_text": [255, 255, 255]
    }
  }
}
AFTERGLOW_FILE

# Create the first set of images for the window frame theme.
"$PYTHON" spotify_bridge.py --paint

# Start the Spotify bridge now, and again at every login.
cat > "$PLIST" <<AFTERGLOW_FILE
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>$PYTHON</string><string>$DIR/spotify_bridge.py</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/afterglow-bridge.log</string>
</dict>
</plist>
AFTERGLOW_FILE
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
for attempt in 1 2 3 4 5; do
  sleep 1
  if launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; then break; fi
done
sleep 1

echo
echo "Afterglow is ready in: $DIR"
if curl -fs -m 5 http://127.0.0.1:47823/now >/dev/null; then
  echo "The Spotify bridge is running. If macOS asks to control Spotify, click Allow."
else
  echo "The Spotify bridge did not start. See $HOME/Library/Logs/afterglow-bridge.log"
fi
echo
echo "LOAD THE EXTENSION"
echo "1. Open chrome://extensions and turn on Developer mode (top right)."
echo "2. If Afterglow is already listed, click its reload arrow and skip step 3."
echo "3. Click Load unpacked and choose: $DIR"
echo
echo "RECOLOR THE TABS AND TOOLBAR TOO (one time)"
echo "4. Click Load unpacked again and choose: $DIR/frame"
echo "   This replaces your current Chrome theme. Afterglow repaints it for"
echo "   every song and turns it off when you turn Afterglow off."
AFTERGLOW_SETUP
