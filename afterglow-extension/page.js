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
