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
