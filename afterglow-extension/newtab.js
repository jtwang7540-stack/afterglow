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
