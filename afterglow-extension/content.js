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
