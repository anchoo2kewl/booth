/* boothMotion player — renders a .boothmotion scene.json deterministically.  API version 1, features 2.
 * See ../FORMAT.md. Depends on GSAP 3 (gsap.parseEase + a paused timeline as the play clock). */
(function () {
  'use strict';
  const SVGNS = 'http://www.w3.org/2000/svg';
  const ANIM_PROPS = ['x', 'y', 'rotation', 'scale', 'scaleX', 'scaleY', 'rotateY', 'opacity', 'draw', 'chars', 'blur', 'dotT'];
  const clamp = (v, a, b) => Math.max(a, Math.min(b, v));
  const lerp = (a, b, p) => a + (b - a) * p;
  const easeCache = {};
  const ease = n => easeCache[n || 'power2.inOut'] || (easeCache[n || 'power2.inOut'] = gsap.parseEase(n || 'power2.inOut') || (p => p));
  const rngFrom = seed => { let s = (seed >>> 0) || 7; return () => (s = (s * 16807) % 2147483647) / 2147483647; };

  let scene = null, base = '', els = {}, order = [], animByEl = {}, effects = {}, stageScale = 1;
  let root, stage, bgLayer, camEl, world, grid, screenLayer, blurNode, blobs = [], grain = null;
  let curT = 0, clock = null, clockProxy = { t: 0 };
  let readyResolve; const ready = new Promise(r => (readyResolve = r));

  // ───────────────────────── helpers
  const color = c => (c && scene && scene.theme && scene.theme.colors && scene.theme.colors[c]) || c;
  const shadow = s => (s && scene.theme.shadows && scene.theme.shadows[s]) || s;
  const font = k => { const f = scene.theme.fonts && scene.theme.fonts[k]; return f ? `'${f.family}', system-ui, sans-serif` : (k || 'system-ui'); };
  const url = p => (/^(https?:|data:|file:|blob:)/.test(p) ? p : base + p);
  const h = (tag, cls, parent) => { const n = document.createElement(tag); if (cls) n.className = cls; if (parent) parent.appendChild(n); return n; };
  const esc = s => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;');

  function buildStage() {
    root = document.getElementById('boothmotion-root') || h('div', null, document.body);
    root.id = 'boothmotion-root'; root.innerHTML = '';
    const { width: W, height: H } = scene.canvas;
    const st = h('style', null, root);
    st.textContent = `#boothmotion-root{position:fixed;inset:0;overflow:hidden;background:#000}
.bm-stage{position:absolute;left:0;top:0;width:${W}px;height:${H}px;overflow:hidden;transform-origin:0 0}
.bm-layer{position:absolute;inset:0;overflow:hidden}
.bm-world{position:absolute;left:0;top:0;width:0;height:0;transform-origin:0 0}
.bm-el{position:absolute;left:0;top:0;transform-origin:0 0}
.bm-text{white-space:pre;-webkit-font-smoothing:antialiased}
.bm-ln{display:block;overflow:hidden;padding-bottom:.14em;margin-bottom:-.14em}
.bm-w{display:inline-block}
.bm-blob{position:absolute;border-radius:50%;left:0;top:0}
.bm-el svg{pointer-events:none}.bm-el svg path{pointer-events:visibleStroke}.bm-gen{pointer-events:none}.bm-layer{pointer-events:none}.bm-el{pointer-events:auto}.bm-stage img{pointer-events:none}`;
    stage = h('div', 'bm-stage', root);
    bgLayer = h('div', 'bm-layer', stage);
    camEl = h('div', 'bm-layer', stage);
    camEl.style.perspective = '2200px'; camEl.style.perspectiveOrigin = `${W / 2}px ${H / 2}px`;
    world = h('div', 'bm-world', camEl);
    screenLayer = h('div', 'bm-layer', stage);
    // motion blur filter
    const svg = document.createElementNS(SVGNS, 'svg'); svg.setAttribute('width', 0); svg.setAttribute('height', 0); svg.style.position = 'absolute';
    svg.innerHTML = `<filter id="bm-mb" x="-5%" y="-5%" width="110%" height="110%" color-interpolation-filters="sRGB"><feGaussianBlur stdDeviation="0 0"/></filter>`;
    root.appendChild(svg); blurNode = svg.querySelector('feGaussianBlur');
    // background
    const bg = scene.theme.background || {};
    stage.style.background = color(bg.color || '#fff');
    blobs = (bg.blobs || []).map(b => { const n = h('div', 'bm-blob', bgLayer); n.style.width = n.style.height = b.r * 2 + 'px'; n.style.background = `radial-gradient(circle, ${color(b.color)} 0%, color-mix(in srgb, ${color(b.color)} 55%, transparent) 30%, color-mix(in srgb, ${color(b.color)} 18%, transparent) 55%, transparent 80%)`; return { b, n }; });
    grid = null;
    if (bg.grid) {
      grid = h('div', 'bm-el', world);
      const g = bg.grid, S = g.extent || 16000;
      Object.assign(grid.style, { left: -S / 2 + 'px', top: -S / 2 + 'px', width: S + 'px', height: S + 'px', backgroundImage: `radial-gradient(circle, ${color(g.color)} ${g.dot}px, transparent ${g.dot + .5}px)`, backgroundSize: `${g.spacing}px ${g.spacing}px`, backgroundPosition: `${S / 2 % g.spacing}px ${S / 2 % g.spacing}px` });
    }
    // finish over everything: a vignette and film grain (theme.background.vignette / grain)
    grain = null;
    if (bg.vignette || bg.grain) {
      const fl = h('div', 'bm-layer', stage);
      if (bg.vignette) { const v = typeof bg.vignette === 'number' ? bg.vignette : (bg.vignette.strength != null ? bg.vignette.strength : .45); fl.style.background = `radial-gradient(ellipse 75% 70% at 50% 50%, rgba(0,0,0,0) 55%, rgba(0,0,0,${v}) 100%)`; }
      if (bg.grain) {
        const g = typeof bg.grain === 'number' ? { opacity: bg.grain } : bg.grain, T = 256;
        // one noise tile, rasterized once; each grain step only moves the layer (no repaint)
        const noise = `<svg xmlns='http://www.w3.org/2000/svg' width='${T}' height='${T}'><filter id='n'><feTurbulence type='fractalNoise' baseFrequency='.85' numOctaves='2' stitchTiles='stitch'/><feColorMatrix values='0 0 0 0 .5  0 0 0 0 .5  0 0 0 0 .5  0 0 0 1.6 -.3'/></filter><rect width='100%' height='100%' filter='url(%23n)'/></svg>`;
        const n = h('div', null, fl);
        Object.assign(n.style, { position: 'absolute', left: -T + 'px', top: -T + 'px', width: W + 2 * T + 'px', height: H + 2 * T + 'px', backgroundImage: `url("data:image/svg+xml,${noise.replace(/"/g, "'").replace(/</g, '%3C').replace(/>/g, '%3E')}")`, backgroundSize: `${T}px ${T}px`, opacity: g.opacity != null ? g.opacity : .06, mixBlendMode: g.blend || 'overlay', willChange: 'transform' });
        grain = { n, fps: g.fps || 12, T, step: -1 };
      }
    }
    fit(); window.addEventListener('resize', fit);
  }
  function fit() {
    if (!scene) return;
    const { width: W, height: H } = scene.canvas;
    const vw = window.innerWidth, vh = window.innerHeight;
    stageScale = Math.min(vw / W, vh / H);
    if (Math.abs(stageScale - 1) < 1e-3) stageScale = 1;
    stage.style.transform = `translate(${(vw - W * stageScale) / 2}px,${(vh - H * stageScale) / 2}px) scale(${stageScale})`;
  }

  // ───────────────────────── fonts & assets
  async function loadFonts() {
    const fonts = scene.theme.fonts || {};
    let css = '';
    for (const k in fonts) { const f = fonts[k]; if (f.src) css += `@font-face{font-family:'${f.family}';src:url(${url(f.src)}) format('woff2');font-weight:${f.weight || '100 900'};}\n`; }
    const st = document.createElement('style'); st.textContent = css; document.head.appendChild(st);
    await Promise.all(Object.values(fonts).map(f => document.fonts.load(`500 20px '${f.family}'`).catch(() => null)));
    await document.fonts.ready;
  }
  async function decodeAssets() {
    const imgs = [...root.querySelectorAll('img')];
    await Promise.all(imgs.map(i => (i.decode ? i.decode().catch(() => null) : null)));
  }

  // ───────────────────────── elements
  function layerOf(e) { let n = e; while (n) { if (n.layer) return n.layer; n = n.parent && els[n.parent] ? els[n.parent].def : null; } return 'world'; }
  function buildElement(def) {
    const prev = els[def.id];
    const node = prev ? prev.node : h('div', 'bm-el');
    [...node.childNodes].forEach(c => { if (!(c.classList && c.classList.contains('bm-el'))) c.remove(); }); node.dataset.id = def.id;
    const p = def.props || {};
    const rec = { def, node, inner: null, path: null, words: null, cache: {}, packets: [] };
    if (def.type === 'text') buildText(rec, p);
    else if (def.type === 'sprite' || def.type === 'image') {
      const a = def.type === 'sprite' ? (scene.assets[p.asset] || {}) : { src: p.src };
      const img = h('img', null, node); img.src = url(a.src); img.draggable = false; img.style.position = 'absolute'; img.style.display = 'block';
      rec.img = img; rec.asset = a;
    } else if (def.type === 'shape') {
      const s = h('div', null, node); s.style.position = 'absolute'; s.style.left = s.style.top = '0'; rec.inner = s;
    } else if (def.type === 'axes') {
      buildAxes(rec, p);
    } else if (def.type === 'path' || def.type === 'graph') {
      const svg = document.createElementNS(SVGNS, 'svg'); svg.setAttribute('width', 1); svg.setAttribute('height', 1); svg.style.overflow = 'visible'; svg.style.position = 'absolute';
      const pth = document.createElementNS(SVGNS, 'path'); pth.setAttribute('fill', 'none'); svg.appendChild(pth);
      node.appendChild(svg); rec.svg = svg; rec.path = pth;
    }
    els[def.id] = rec;
    styleStatic(rec);
    return rec;
  }
  function buildText(rec, p) {
    const node = rec.node; node.classList.add('bm-text');
    const wordsAnim = (animByEl[rec.def.id] || []).some(a => presetOf(a) === 'words-in' || presetOf(a) === 'words-out');
    const writeAnim = (animByEl[rec.def.id] || []).some(a => presetOf(a) === 'write' || presetOf(a) === 'create');
    const spans = p.spans || [{ text: p.text == null ? '' : String(p.text) }];
    if (writeAnim && !wordsAnim) {
      // a span per character, so Write can outline and fill them one after another
      rec.chars = [];
      spans.forEach(sp => Array.from(String(sp.text)).forEach(ch => {
        if (ch === '\n') { node.appendChild(document.createTextNode('\n')); return; }
        const c = h('span', null, node); c.textContent = ch; if (sp.color) c.style.color = color(sp.color); if (sp.weight) c.style.fontWeight = sp.weight;
        if (ch.trim()) rec.chars.push(c);
      }));
    } else if (wordsAnim) {
      // one masked line per explicit "\n"; words animate inside
      const lines = [[]];
      spans.forEach(s => String(s.text).split('\n').forEach((part, i) => { if (i) lines.push([]); lines[lines.length - 1].push({ ...s, text: part }); }));
      rec.words = [];
      lines.forEach(ln => {
        const l = h('span', 'bm-ln', node);
        ln.forEach(s => s.text.split(' ').forEach((w, i, arr) => {
          if (w) { const sp = h('span', 'bm-w', l); sp.textContent = w; if (s.color) sp.style.color = color(s.color); if (s.weight) sp.style.fontWeight = s.weight; rec.words.push(sp); }
          if (i < arr.length - 1 || (w && s !== ln[ln.length - 1])) l.appendChild(document.createTextNode(' '));
        }));
      });
    } else {
      rec.spans = spans.map(s => { const sp = h('span', null, node); sp.textContent = s.text; if (s.color) sp.style.color = color(s.color); if (s.weight) sp.style.fontWeight = s.weight; return { sp, text: String(s.text) }; });
      if (p.caret) { rec.caret = h('span', null, node); Object.assign(rec.caret.style, { display: 'inline-block', width: '3px', height: '0.95em', background: color(p.caret), verticalAlign: '-0.12em', marginLeft: '2px' }); }
    }
  }
  function styleStatic(rec) {
    const { def, node } = rec, p = def.props || {};
    const parent = def.parent && els[def.parent];
    const host = parent ? parent.node : (layerOf(def) === 'screen' ? screenLayer : world);
    if (node.parentNode !== host) host.appendChild(node);
    node.style.zIndex = p.z || 0;
    node.style.overflow = p.clip ? 'hidden' : '';
    const w = p.w || 0, hh = p.h || 0;
    node.style.width = w ? w + 'px' : ''; node.style.height = hh ? hh + 'px' : '';
    if (def.type === 'text') {
      Object.assign(node.style, { fontFamily: font(p.font), fontSize: (p.size || 24) + 'px', fontWeight: p.weight || 400, color: color(p.color || '#000'), letterSpacing: (p.letterSpacing || 0) + 'em', lineHeight: p.lineHeight ? p.lineHeight + 'px' : 'normal', textTransform: p.uppercase ? 'uppercase' : 'none', textAlign: p.align || 'left' });
      if (!w) node.style.width = '';
      // features 3: a text with a width wraps at it (wrap: false keeps one line per "\n")
      node.style.whiteSpace = w && p.wrap !== false ? 'pre-wrap' : '';
    } else if (def.type === 'shape') {
      const s = rec.inner;
      Object.assign(s.style, { width: w + 'px', height: hh + 'px', background: color(p.fill || 'transparent'), borderRadius: p.shape === 'ellipse' ? '50%' : (p.radius || 0) + 'px', boxShadow: shadow(p.shadow) || 'none', boxSizing: 'border-box' });
      if (p.stroke) s.style.border = `${p.strokeWidth || 1}px ${p.dash ? 'dashed' : 'solid'} ${color(p.stroke)}`; else s.style.border = 'none';
    } else if (def.type === 'path' || def.type === 'graph') {
      const pth = rec.path;
      if (def.type === 'path') pth.setAttribute('d', p.d || '');
      pth.setAttribute('fill', def.type === 'path' && p.fill ? color(p.fill) : 'none');
      pth.setAttribute('stroke', p.stroke === 'none' ? 'none' : color(p.stroke || '#000')); pth.setAttribute('stroke-width', p.strokeWidth || (def.type === 'graph' ? 4 : 2));
      pth.setAttribute('stroke-linecap', p.cap || 'round'); pth.setAttribute('stroke-linejoin', 'round');
      rec.len = pth.getAttribute('d') ? pth.getTotalLength() : 0;
      rec.dash = p.dash || null;
      if (p.arrow) {
        let ah = rec.svg.querySelector('.ah'); if (!ah) { ah = document.createElementNS(SVGNS, 'path'); ah.setAttribute('class', 'ah'); rec.svg.appendChild(ah); }
        ah.setAttribute('fill', color(p.stroke || '#000')); rec.arrow = ah;
      }
      // packets for flow presets
      rec.packets.forEach(c => c.remove()); rec.packets = [];
    } else if (def.type === 'sprite' || def.type === 'image') {
      const a = rec.asset || {}, img = rec.img;
      const pad = a.pad || 0, aw = a.width || w, ah = a.height || hh;
      const cw = Math.max(1, aw - 2 * pad), ch = Math.max(1, ah - 2 * pad);
      const kx = (w || cw) / cw, ky = (hh || ch) / ch;
      Object.assign(img.style, { width: aw * kx + 'px', height: ah * ky + 'px', left: -pad * kx + 'px', top: -pad * ky + 'px' });
    }
  }

  // ───────────────────────── animations
  function expand() {
    animByEl = {}; effects = {};
    (scene.animations || []).forEach(a => { (animByEl[a.target] = animByEl[a.target] || []).push(a); });
    for (const id in els) expandFor(id);
  }
  function expandFor(id) {
    const rec = els[id]; if (!rec) return;
    (rec.gen || []).forEach(n => n.remove()); rec.gen = [];
    const p = rec.def.props || {};
    const tracks = {}; const fx = [];
    const push = (prop, t, v, e) => { (tracks[prop] = tracks[prop] || []).push([t, v, e]); };
    const type = rec.def.type, drawable = type === 'path' || type === 'graph' || type === 'axes';
    rec.fillAfterDraw = false;
    if (type === 'code' || type === 'math') buildGlyphs(rec);
    else if (type === 'graph') buildGraph(rec);
    else if (type === 'path') buildPathMorphs(rec);
    const baseV = k => (p[k] != null ? p[k] : (k === 'opacity' || k === 'scale' ? 1 : (k === 'draw' ? 1 : (k === 'chars' ? -1 : 0))));
    (animByEl[id] || []).forEach(a => {
      if (a.tracks) for (const k in a.tracks) a.tracks[k].forEach(([t, v, e]) => push(k, t, v, e));
      if (!a.preset) return;
      const s = a.start || 0, d = a.duration != null ? a.duration : .6, q = a.params || {}, e2 = a.ease;
      switch (presetOf(a)) {
        case 'fade-in':
          push('opacity', s, 0); push('opacity', s + d, q.to != null ? q.to : baseV('opacity'), e2 || 'power3.out');
          if (q.dx) { push('x', s, baseV('x') - q.dx); push('x', s + d, baseV('x'), e2 || 'power3.out'); }
          if (q.dy) { push('y', s, baseV('y') - q.dy); push('y', s + d, baseV('y'), e2 || 'power3.out'); }
          break;
        case 'fade-out':
          push('opacity', s, q.from != null ? q.from : null); push('opacity', s + d, q.to || 0, e2 || 'power3.out');
          if (q.dx) { push('x', s, null); push('x', s + d, baseV('x') + q.dx, e2 || 'power3.in'); }
          if (q.dy) { push('y', s, null); push('y', s + d, baseV('y') + q.dy, e2 || 'power3.in'); }
          break;
        case 'write': case 'create':
          // drawn things draw on; text, code and math are written glyph by glyph (per frame); shapes are created (per frame)
          if (drawable) { push('draw', s, 0); push('draw', s + d, 1, e2 || 'power1.inOut'); rec.fillAfterDraw = true; }
          else if (type === 'shape' || type === 'sprite' || type === 'image' || type === 'group') { if (type === 'shape') fx.push(a); else { push('opacity', s, 0); push('opacity', s + d, baseV('opacity'), e2 || 'power2.out'); } }
          break;
        case 'transform':
          if (type === 'code' || type === 'math' || type === 'graph' || (type === 'path' && typeof q.to === 'string')) break; // states, built above
          ['x', 'y', 'scale', 'rotation', 'opacity', 'rotateY', 'w', 'h'].forEach(k => { const v = q.to && typeof q.to === 'object' ? q.to[k] : q[k]; if (v != null) { push(k, s, null); push(k, s + d, v, e2 || 'power2.inOut'); } });
          break;
        case 'trace': push('dotT', s, q.from != null ? q.from : 0); push('dotT', s + d, q.to != null ? q.to : 1, e2 || 'power1.inOut'); break;
        case 'pop-in': {
          push('opacity', s, 0); push('opacity', s + Math.min(d, .35), baseV('opacity'), 'power2.out');
          push('scale', s, q.from != null ? q.from : .6); push('scale', s + d, baseV('scale'), e2 || 'back.out(1.6)');
          if (q.dx) { push('x', s, baseV('x') + q.dx); push('x', s + d, baseV('x'), e2 || 'back.out(1.6)'); }
          if (q.dy) { push('y', s, baseV('y') + q.dy); push('y', s + d, baseV('y'), e2 || 'back.out(1.6)'); }
          if (q.rotate) { push('rotation', s, baseV('rotation') + q.rotate); push('rotation', s + d, baseV('rotation'), e2 || 'back.out(1.6)'); }
          break;
        }
        case 'slide-in':
          push('opacity', s, 0); push('opacity', s + Math.min(d, .4), baseV('opacity'), 'power2.out');
          if (q.dx) { push('x', s, baseV('x') + q.dx); push('x', s + d, baseV('x'), e2 || 'expo.out'); }
          if (q.dy) { push('y', s, baseV('y') + q.dy); push('y', s + d, baseV('y'), e2 || 'expo.out'); }
          if (q.rotate) { push('rotation', s, baseV('rotation') + q.rotate); push('rotation', s + d, baseV('rotation'), e2 || 'expo.out'); }
          if (q.from != null) { push('scale', s, q.from); push('scale', s + d, baseV('scale'), e2 || 'expo.out'); }
          if (q.rotateY != null) { push('rotateY', s, q.rotateY); push('rotateY', s + d, 0, e2 || 'expo.out'); }
          break;
        case 'slide-out':
          push('opacity', s + d * .4, null); push('opacity', s + d, 0, 'power2.in');
          if (q.dx) { push('x', s, null); push('x', s + d, baseV('x') + q.dx, e2 || 'power2.in'); }
          if (q.dy) { push('y', s, null); push('y', s + d, baseV('y') + q.dy, e2 || 'power2.in'); }
          break;
        case 'move-to': ['x', 'y', 'scale', 'rotation', 'opacity', 'rotateY'].forEach(k => { if (q[k] != null) { push(k, s, null); push(k, s + d, q[k], e2 || 'power3.inOut'); } }); break;
        case 'draw-on': push('draw', s, 0); push('draw', s + d, 1, e2 || 'power3.inOut'); break;
        case 'draw-off': push('draw', s, null); push('draw', s + d, 0, e2 || 'power3.in'); break;
        case 'type-on': { const L = (rec.def.type === 'code' ? String(p.code || '') : p.spans ? p.spans.map(x => x.text).join('') : String(p.text || '')).length; push('chars', s, 0); push('chars', s + d, L, e2 || 'none'); push('chars', s + d + 1e-3, -1, 'none'); break; }
        case 'swing': push('rotation', s, null); push('rotation', s + d, q.to || 0, e2 || 'bounce.out'); break;
        case 'stamp':
          push('opacity', s, 0); push('opacity', s + d * .3, 1, 'power2.out');
          push('scale', s, q.from || 2.6); push('scale', s + d, baseV('scale'), e2 || 'back.out(2.4)');
          push('rotation', s, (q.rotate != null ? q.rotate : -6) - 8); push('rotation', s + d, baseV('rotation'), e2 || 'back.out(2.4)'); break;
        default: fx.push(a); // effect presets evaluated per frame
      }
    });
    // resolve null placeholders (= value just before this key)
    for (const k in tracks) {
      const arr = tracks[k].sort((a, b) => a[0] - b[0]);
      for (let i = 0; i < arr.length; i++) if (arr[i][1] == null) arr[i][1] = i ? arr[i - 1][1] : baseV(k);
    }
    rec.tracks = tracks; rec.fx = fx;
    // shatter fragments
    fx.filter(a => presetOf(a) === 'shatter').forEach(a => buildShatter(rec, a));
    fx.filter(a => presetOf(a) === 'pulse').forEach(a => buildPulse(rec, a));
    fx.filter(a => presetOf(a) === 'flow').forEach(a => buildFlow(rec, a));
    fx.filter(a => presetOf(a) === 'create' || presetOf(a) === 'write').forEach(a => buildCreate(rec, a));
    fx.filter(a => presetOf(a) === 'circumscribe').forEach(a => buildCircumscribe(rec, a));
  }
  function buildShatter(rec, a) {
    const q = a.params || {}, R = rngFrom(q.seed || 11), n = q.pieces || 18, cols = q.colors || ['#c98a64', '#a65a35'];
    const p = rec.def.props, host = rec.node.parentNode;
    a._frags = [];
    for (let i = 0; i < n; i++) {
      const f = h('div', 'bm-gen', host); f.style.position = 'absolute'; f.style.left = f.style.top = '0'; rec.gen.push(f);
      const w = 10 + R() * 26, hh = 8 + R() * 18;
      Object.assign(f.style, { width: w + 'px', height: hh + 'px', borderRadius: '3px', background: color(cols[i % cols.length]), zIndex: (p.z || 0) + 1 });
      a._frags.push({ f, ox: (p.x || 0) + (q.originX || 0) + R() * (q.width || p.w || 200), oy: (p.y || 0) + (q.originY || 0) + R() * (q.height || p.h || 50), vx: (q.spreadX != null ? q.spreadX : -320) * (.25 + R() * .75), vy: (q.spreadY != null ? q.spreadY : 300) * (R() - .5), r: (R() - .5) * 400 });
    }
  }
  function buildPulse(rec, a) {
    const q = a.params || {}, ring = h('div', 'bm-gen', rec.node); ring.style.position = 'absolute'; rec.gen.push(ring);
    const p = rec.def.props, w = q.size || p.w || 100, hh = q.size || p.h || 100;
    Object.assign(ring.style, { width: w + 'px', height: hh + 'px', borderRadius: '50%', border: `${q.width || 3}px solid ${color(q.color || '#000')}`, boxSizing: 'border-box', opacity: 0, left: ((p.w || w) - w) / 2 + 'px', top: ((p.h || hh) - hh) / 2 + 'px', transformOrigin: '50% 50%', pointerEvents: 'none' });
    a._ring = ring;
  }
  function buildFlow(rec, a) {
    const q = a.params || {};
    a._dots = [];
    for (let i = 0; i < (q.count || 3); i++) { const c = document.createElementNS(SVGNS, 'circle'); c.setAttribute('r', q.radius || 7); c.setAttribute('fill', color(q.color || '#000')); c.setAttribute('opacity', 0); rec.svg.appendChild(c); a._dots.push(c); rec.gen.push(c); }
  }
  function sample(arr, t) {
    if (t <= arr[0][0]) return arr[0][1];
    for (let i = 1; i < arr.length; i++) {
      if (t < arr[i][0]) { const a = arr[i - 1], b = arr[i]; const span = b[0] - a[0]; const k = span <= 0 ? 1 : ease(b[2])((t - a[0]) / span); return lerp(a[1], b[1], k); }
    }
    return arr[arr.length - 1][1];
  }

  // ───────────────────────── per-frame render
  function propsAt(rec, t) {
    const p = Object.assign({}, rec.def.props);
    for (const k in rec.tracks) p[k] = sample(rec.tracks[k], t);
    for (const a of rec.fx) {
      const s = a.start || 0, d = a.duration != null ? a.duration : 1, q = a.params || {};
      if (presetOf(a) === 'drift') { if (t > s) p[q.prop || 'y'] = (p[q.prop || 'y'] || 0) + (Math.min(t, s + d) - s) * (q.velocity || 0); }
      else if (presetOf(a) === 'spin') { if (t > s) p.rotation = (p.rotation || 0) + (Math.min(t, s + d) - s) * (q.speed || 4); }
      else if (presetOf(a) === 'wobble') { if (t > s && t < s + d) { const k = clamp((t - s) / .4, 0, 1) * clamp((s + d - t) / .3, 0, 1); p.rotation = (p.rotation || 0) + Math.sin((t - s) * (q.freq || 3.2)) * (q.amp || 7) * k; } }
      else if (presetOf(a) === 'bump') { if (t >= s && t < s + .6) p.scale = (p.scale == null ? 1 : p.scale) * (1 + (q.amount || .06) * Math.exp(-(t - s) * 7) * Math.cos((t - s) * 18)); }
      else if (presetOf(a) === 'shake') { const ts = t - s; if (ts > 0 && ts < d) { const k = Math.exp(-ts * 9); p.x = (p.x || 0) + Math.sin(ts * (q.freq || 60)) * (q.amp || 8) * k; p.y = (p.y || 0) + Math.cos(ts * (q.freq || 60) * .8) * (q.amp || 8) * .7 * k; } }
      else if (presetOf(a) === 'shatter') { if (t >= s) p.opacity = 0; }
      else if (presetOf(a) === 'indicate') { const u = (t - s) / d; if (u > 0 && u < 1) p.scale = (p.scale == null ? 1 : p.scale) * (1 + ((q.scale || 1.2) - 1) * thereAndBack(u)); }
    }
    return p;
  }
  function applyEl(rec, t) {
    const p = propsAt(rec, t), def = rec.def, n = rec.node;
    if (rec.g) {
      applyGlyphs(rec, p, t);
      const sz = `${(p.w || rec.autoW).toFixed(1)}x${(p.h || rec.autoH).toFixed(1)}`;
      if (rec.cache.sz !== sz) { n.style.width = (p.w || rec.autoW) + 'px'; n.style.height = (p.h || rec.autoH) + 'px'; rec.cache.sz = sz; }
    }
    const w = p.w || rec.autoW || 0, hh = p.h || rec.autoH || 0, ax = p.anchorX || 0, ay = p.anchorY || 0;
    const sx = (p.scaleX != null ? p.scaleX : 1) * (p.scale != null ? p.scale : 1), sy = (p.scaleY != null ? p.scaleY : 1) * (p.scale != null ? p.scale : 1);
    const tr = `translate(${(p.x || 0) - ax * w}px,${(p.y || 0) - ay * hh}px)${p.rotateY ? ` rotateY(${p.rotateY}deg)` : ''}${p.rotation ? ` rotate(${p.rotation}deg)` : ''}${sx !== 1 || sy !== 1 ? ` scale(${sx},${sy})` : ''}`;
    if (rec.cache.tr !== tr) { n.style.transform = tr; rec.cache.tr = tr; }
    const org = `${ax * w}px ${ay * hh}px`; if (rec.cache.org !== org) { n.style.transformOrigin = org; rec.cache.org = org; }
    const op = p.visible === false ? 0 : clamp(p.opacity == null ? 1 : p.opacity, 0, 1);
    if (rec.cache.op !== op) { n.style.opacity = op; n.style.visibility = op <= 0.001 ? 'hidden' : 'visible'; rec.cache.op = op; }
    let glow = '', tint = null;
    for (const a of rec.fx) if (presetOf(a) === 'indicate') {
      const u = (t - (a.start || 0)) / (a.duration != null ? a.duration : 1), q = a.params || {};
      if (u > 0 && u < 1) { const e = thereAndBack(u), c = color(q.color || '#e8b931'); if (def.type === 'text' || def.type === 'math') tint = `color-mix(in srgb, ${c} ${(e * 100).toFixed(1)}%, ${color(def.props.color || '#000')})`; else glow = ` drop-shadow(0 0 ${(e * 14).toFixed(2)}px ${c})`; }
    }
    if (def.type === 'text' || def.type === 'math') { const c = tint || color(def.props.color || '#000'); if (rec.cache.tint !== c) { n.style.color = c; rec.cache.tint = c; } }
    const bl = (p.blur ? `blur(${p.blur}px)` : '') + glow; if (rec.cache.bl !== bl) { n.style.filter = bl; rec.cache.bl = bl; }
    if (def.type === 'path' && rec.pm) { const d = pathDAt(rec, t); if (rec.cache.pd !== d) { rec.path.setAttribute('d', d); rec.len = rec.path.getTotalLength(); rec.cache.pd = d; rec.cache.da = rec.cache.off = null; } }
    if (def.type === 'graph') applyGraph(rec, p, t);
    if (def.type === 'axes') applyAxes(rec, p);
    if (def.type === 'text' && rec.chars) applyTextWrite(rec, t);
    if ((def.type === 'path' || def.type === 'graph') && rec.len) {
      const L = rec.len, dr = clamp(p.draw == null ? 1 : p.draw, 0, 1);
      if (def.type === 'path' && def.props.fill) { const fo = ((rec.fillAfterDraw ? clamp((dr - .7) / .3, 0, 1) : 1) * (def.props.fillOpacity != null ? def.props.fillOpacity : 1)).toFixed(3); if (rec.cache.fo !== fo) { rec.path.setAttribute('fill-opacity', fo); rec.cache.fo = fo; } }
      if (rec.dash) {
        // dashed path drawn on: dash pattern truncated at the drawn length
        const [on, off] = rec.dash; const parts = []; let acc = 0, drawn = L * dr;
        while (acc < drawn) { const seg = Math.min(on, drawn - acc); parts.push(seg); acc += seg; if (acc >= drawn) break; parts.push(off); acc += off; }
        parts.push(L + 10);
        const da = (parts.length % 2 ? parts.concat([0]) : parts).join(' ');
        const da2 = dr >= 1 ? `${on} ${off}` : (dr <= 0 ? `0 ${L + 10}` : da);
        if (rec.cache.da !== da2) { rec.path.setAttribute('stroke-dasharray', da2); rec.cache.da = da2; }
      } else {
        const da = `${L} ${L + 10}`, off = (L * (1 - dr)).toFixed(2);
        if (rec.cache.da !== da) { rec.path.setAttribute('stroke-dasharray', da); rec.cache.da = da; }
        if (rec.cache.off !== off) { rec.path.setAttribute('stroke-dashoffset', off); rec.cache.off = off; }
      }
      if (rec.arrow) {
        const end = rec.path.getPointAtLength(L * dr), back = rec.path.getPointAtLength(Math.max(0, L * dr - 14));
        const ang = Math.atan2(end.y - back.y, end.x - back.x), s = 9 + (def.props.strokeWidth || 2) * 2;
        rec.arrow.setAttribute('d', `M ${end.x + Math.cos(ang) * 2} ${end.y + Math.sin(ang) * 2} L ${end.x - Math.cos(ang - .45) * s} ${end.y - Math.sin(ang - .45) * s} L ${end.x - Math.cos(ang + .45) * s} ${end.y - Math.sin(ang + .45) * s} Z`);
        rec.arrow.setAttribute('opacity', dr > .02 ? 1 : 0);
      }
    }
    if (def.type === 'text' && rec.spans) {
      const c = p.chars == null ? -1 : Math.round(p.chars);
      if (rec.cache.ch !== c) {
        let left = c < 0 ? Infinity : c;
        rec.spans.forEach(s => { const k = Math.max(0, Math.min(s.text.length, left)); s.sp.textContent = s.text.slice(0, k); left -= k; });
        rec.cache.ch = c;
      }
      if (rec.caret) { const on = c >= 0 && (Math.floor(t * 2.5) % 2 === 0 || (p.chars % 1 !== 0)); rec.caret.style.opacity = c < 0 ? 0 : (on ? 1 : 0); }
    }
    // effect presets with their own visuals
    for (const a of rec.fx) {
      const s = a.start || 0, q = a.params || {};
      if (a._create && rec.inner) {
        const u = (t - s) / (a.duration != null ? a.duration : 1.2), dr = clamp(u / .75, 0, 1), fill = clamp((u - .55) / .45, 0, 1);
        a._create.parentNode.style.display = u >= 1 ? 'none' : '';
        a._create.setAttribute('stroke-dasharray', `${dr.toFixed(4)} 2`);
        a._create.setAttribute('opacity', u <= 0 ? 0 : 1);
        setOp(rec.inner, u >= 1 ? 1 : fill);
        continue;
      }
      if (a._circ) { applyCircumscribe(rec, a, p, t); continue; }
      if (presetOf(a) === 'pulse' && a._ring) {
        const d = a.duration || .9, k = (t - s) / d;
        if (k < 0 || k >= 1) a._ring.style.opacity = 0; else { const e = ease('power3.out')(k); a._ring.style.opacity = (q.opacity || .85) * (1 - e); a._ring.style.transform = `scale(${1 + (q.grow || .45) * e})`; }
      } else if (presetOf(a) === 'flow' && a._dots) {
        const until = q.until != null ? q.until : 1e9, on = clamp(Math.min((t - s) / .4, (until - t) / .4), 0, 1) * (p.opacity == null ? 1 : 1);
        a._dots.forEach((c, i) => {
          const ph = (((t - s) * (q.speed || .55) + i / a._dots.length) % 1 + 1) % 1;
          const pt = rec.path.getPointAtLength(ph * rec.len);
          c.setAttribute('cx', pt.x); c.setAttribute('cy', pt.y);
          c.setAttribute('opacity', t < s ? 0 : on * Math.min(1, ph * 6, (1 - ph) * 6));
        });
      } else if (presetOf(a) === 'shatter' && a._frags) {
        const k = t - s, d = a.duration || 1.2;
        a._frags.forEach(fr => {
          if (k < 0 || k > d) { fr.f.style.opacity = 0; fr.f.style.visibility = 'hidden'; return; }
          const u = k / d, ex = ease('expo.out')(u), ey = ease('power2.in')(u);
          fr.f.style.visibility = 'visible';
          fr.f.style.opacity = u < .6 ? 1 : clamp((1 - u) / .4, 0, 1);
          fr.f.style.transform = `translate(${fr.ox + fr.vx * ex}px,${fr.oy + (fr.vy + 260) * ey}px) rotate(${fr.r * ex}deg)`;
        });
      }
    }
    if (rec.words) {
      const ins = (animByEl[def.id] || []).filter(a => presetOf(a) === 'words-in'), outs = (animByEl[def.id] || []).filter(a => presetOf(a) === 'words-out');
      const N = rec.words.length;
      rec.words.forEach((w, i) => {
        let y = 0, r = 0;
        const ai = ins[0], ao = outs[0];
        if (ai) { const st = ai.params && ai.params.stagger != null ? ai.params.stagger : .055, d = ai.duration || .9, rise = (ai.params && ai.params.rise) || 115; const k = clamp((t - ai.start - i * st) / d, 0, 1); const e = ease(ai.ease || 'expo.out')(k); y = rise * (1 - e); r = 4 * (1 - e); }
        if (ao && t >= ao.start) { const st = ao.params && ao.params.stagger != null ? ao.params.stagger : .015, d = ao.duration || .45; const k = clamp((t - ao.start - i * st) / d, 0, 1); y -= 115 * ease(ao.ease || 'power3.in')(k); }
        const tr = `translateY(${y.toFixed(2)}%) rotate(${r.toFixed(2)}deg)`;
        if (w._tr !== tr) { w.style.transform = tr; w._tr = tr; }
      });
    }
  }

  // ───────────────────────── manim-style motion (code, math, axes/graph, morphs; presets write/create/transform/indicate/circumscribe)
  // Ideas from 3b1b/manim (MIT), rebuilt for the DOM: every frame is still a pure function of t.
  const presetCache = new WeakMap();
  const PRESET_ALIAS = { write: 'write', create: 'create', fadein: 'fade-in', fadeout: 'fade-out', transform: 'transform', morph: 'transform', indicate: 'indicate', circumscribe: 'circumscribe', focus: 'focus', unfocus: 'focus', trace: 'trace' };
  function presetOf(a) {
    if (!a || !a.preset) return null;
    let v = presetCache.get(a);
    if (v === undefined) { const k = String(a.preset).replace(/([a-z])([A-Z])/g, '$1-$2').toLowerCase(); v = PRESET_ALIAS[k.replace(/[-_ ]/g, '')] || k; presetCache.set(a, v); }
    return v;
  }
  const thereAndBack = u => { const k = clamp(u, 0, 1); return k < .5 ? ease('power2.inOut')(k * 2) : ease('power2.inOut')(2 - k * 2); };
  const vis = (n, on) => { const v = on ? '' : 'none'; if (n && n._vis !== v) { n.style.display = v; n._vis = v; } };
  const setTr = (n, tr) => { if (n._tr !== tr) { n.style.transform = tr; n._tr = tr; } };
  const setOp = (n, o) => { o = Math.round(o * 1000) / 1000; if (n._op !== o) { n.style.opacity = o; n._op = o; } };

  // Code palettes (dark default; theme "light" or props.palette override).
  const CODE_DARK = { bg: '#1e2230', text: '#d8dee9', comment: '#7d8799', keyword: '#c792ea', string: '#a5d6a7', 'template-string': '#a5d6a7', char: '#a5d6a7', number: '#f78c6c', boolean: '#f78c6c', constant: '#f78c6c', function: '#82aaff', 'class-name': '#ffcb6b', builtin: '#ffcb6b', operator: '#89ddff', punctuation: '#a6accd', property: '#f07178', variable: '#f07178', regex: '#89ddff', tag: '#f07178', 'attr-name': '#ffcb6b', decorator: '#ffcb6b', annotation: '#ffcb6b', focus: '#ffcb6b', lineNo: '#4c566a' };
  const CODE_LIGHT = { bg: '#f7f7f2', text: '#2b2f36', comment: '#8a919c', keyword: '#8e44ad', string: '#2e7d32', 'template-string': '#2e7d32', char: '#2e7d32', number: '#c0592a', boolean: '#c0592a', constant: '#c0592a', function: '#1f5fbf', 'class-name': '#9a6700', builtin: '#9a6700', operator: '#0e7490', punctuation: '#5b6270', property: '#b42318', variable: '#b42318', regex: '#0e7490', tag: '#b42318', 'attr-name': '#9a6700', decorator: '#9a6700', annotation: '#9a6700', focus: '#c0592a', lineNo: '#b0b4ba' };
  const codePalette = p => Object.assign({}, p.theme === 'light' ? CODE_LIGHT : CODE_DARK, p.palette || {});
  const codeFont = p => (p.font && scene.theme.fonts && scene.theme.fonts[p.font]) ? font(p.font) : (p.font || "'SF Mono', 'JetBrains Mono', Menlo, Consolas, monospace");

  /** Tokens of `code` for display and diffing: words, numbers, single punctuation, runs of spaces, newlines. */
  function codeTokens(code, lang) {
    const out = [], re = /\n|[ \t]+|[A-Za-z_$@][\w$]*|\d[\w.]*|[^\sA-Za-z_$@\d]/g;
    const push = (text, type) => { let m; re.lastIndex = 0; while ((m = re.exec(text))) out.push({ text: m[0], type }); };
    const P = window.Prism, g = P && P.languages && P.languages[(lang || '').toLowerCase()];
    if (g) {
      const walk = (toks, parent) => toks.forEach(t => {
        if (typeof t === 'string') push(t, parent);
        else if (Array.isArray(t.content)) walk(t.content, t.type);
        else push(String(t.content), t.type);
      });
      try { walk(P.tokenize(code, g), null); return out; } catch (e) { out.length = 0; }
    }
    push(code, null);
    return out;
  }

  /** LCS of two key arrays → [[i, j], …]; then equal keys left over pair up in order (moved tokens glide too). */
  function matchKeys(a, b) {
    const n = a.length, m = b.length, W = m + 1;
    const dp = new Uint16Array((n + 1) * W);
    for (let i = n - 1; i >= 0; i--) for (let j = m - 1; j >= 0; j--)
      dp[i * W + j] = a[i] === b[j] ? dp[(i + 1) * W + j + 1] + 1 : Math.max(dp[(i + 1) * W + j], dp[i * W + j + 1]);
    const pairs = [], ua = new Set(), ub = new Set();
    for (let i = 0, j = 0; i < n && j < m;) {
      if (a[i] === b[j]) { pairs.push([i, j]); ua.add(i); ub.add(j); i++; j++; }
      else if (dp[(i + 1) * W + j] >= dp[i * W + j + 1]) i++; else j++;
    }
    const left = {};
    a.forEach((k, i) => { if (!ua.has(i) && k.trim()) (left[k] = left[k] || []).push(i); });
    b.forEach((k, j) => { if (ub.has(j)) return; const q = left[k]; if (q && q.length) { pairs.push([q.shift(), j]); } });
    return pairs;
  }

  /** A measuring box inside `rec.node`; `k` cancels any scale between it and the screen. */
  function measureBox(rec) {
    const box = h('div', 'bm-gen', rec.node);
    Object.assign(box.style, { position: 'absolute', left: '0', top: '0', visibility: 'hidden', whiteSpace: 'pre' });
    return box;
  }
  function relRect(n, box) {
    const r = n.getBoundingClientRect(), b = box.getBoundingClientRect(), k = (box.offsetWidth ? b.width / box.offsetWidth : 1) || 1;
    return { x: (r.left - b.left) / k, y: (r.top - b.top) / k, w: r.width / k, h: r.height / k };
  }

  /** Lay out code as glyph items: {key, text, x, y, w, h, color, line, c0, ws}. */
  function layoutCode(rec, code) {
    const p = rec.def.props || {}, pal = codePalette(p), size = p.size || 28, lh = p.lineHeight || Math.round(size * 1.5), pad = p.padding != null ? p.padding : Math.round(size * 1.1);
    const gutter = p.lineNumbers ? Math.round(size * 2.2) : 0;
    const box = measureBox(rec);
    Object.assign(box.style, { font: `${p.weight || 400} ${size}px/${lh}px ${codeFont(p)}`, left: pad + gutter + 'px', top: pad + 'px' });
    const toks = codeTokens(String(code == null ? '' : code), p.lang), spans = [];
    toks.forEach(t => { if (t.text === '\n') box.appendChild(document.createTextNode('\n')); else { const s = h('span', null, box); s.textContent = t.text; spans.push([t, s]); } });
    const items = []; let c0 = 0, line = 1, ti = 0, maxW = 0;
    toks.forEach(t => {
      if (t.text === '\n') { line++; c0++; return; }
      const s = spans[ti++][1], r = relRect(s, box);
      const ws = !t.text.trim();
      items.push({ key: t.text, text: t.text, x: r.x + pad + gutter, y: (line - 1) * lh + pad, w: r.w, h: lh, color: pal[t.type] || pal.text, type: t.type, line, c0, ws, fs: size });
      maxW = Math.max(maxW, r.x + r.w);
      c0 += t.text.length;
    });
    box.remove();
    return { items, lines: line, lh, pad, gutter, size, pal, w: Math.ceil(maxW + 2 * pad + gutter), h: line * lh + 2 * pad, font: `${p.weight || 400} ${size}px/${lh}px ${codeFont(p)}` };
  }

  /** Lay out TeX with KaTeX: one glyph item per character (its own font baked in), plus the skeleton (rules, roots). */
  function layoutMath(rec, tex) {
    const p = rec.def.props || {}, size = p.size || 56;
    const box = measureBox(rec);
    Object.assign(box.style, { fontSize: size + 'px', color: color(p.color || '#000'), whiteSpace: 'nowrap', lineHeight: 'normal' });
    const K = window.katex;
    if (K) { try { box.innerHTML = K.renderToString(String(tex == null ? '' : tex), { displayMode: p.display !== false, throwOnError: false, output: 'html' }); } catch (e) { box.textContent = String(tex); } }
    else box.textContent = String(tex);
    const kd = box.querySelector('.katex-display'); if (kd) kd.style.margin = '0';
    const root = box.querySelector('.katex-html') || box;
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT), texts = [];
    while (walker.nextNode()) if (walker.currentNode.nodeValue.trim()) texts.push(walker.currentNode);
    const chars = [];
    texts.forEach(tn => {
      const frag = document.createDocumentFragment();
      for (const ch of Array.from(tn.nodeValue)) { const s = document.createElement('span'); s.className = 'bm-gc'; s.textContent = ch; frag.appendChild(s); chars.push(s); }
      tn.parentNode.replaceChild(frag, tn);
    });
    const base = getComputedStyle(box).color;
    const bb = relRect(box.firstElementChild || box, box);
    const items = chars.map(s => {
      const r = relRect(s, box), cs = getComputedStyle(s);
      const fs = parseFloat(cs.fontSize) || size;
      return { key: s.textContent, text: s.textContent, x: r.x, y: r.y, w: r.w, h: r.h, fs, ws: !s.textContent.trim(),
               style: `font-family:${cs.fontFamily};font-size:${fs}px;font-style:${cs.fontStyle};font-weight:${cs.fontWeight};line-height:${r.h}px;height:${r.h}px` + (cs.color !== base ? `;color:${cs.color}` : '') };
    });
    // The skeleton keeps KaTeX's own layout with the characters hidden: fraction bars, roots, delimiters drawn as SVG.
    chars.forEach(s => (s.style.visibility = 'hidden'));
    box.style.visibility = ''; box.style.color = ''; box.className = 'bm-gen bm-skel';
    return { items, skel: box, w: Math.ceil(Math.max(bb.x + bb.w, ...items.map(i => i.x + i.w), 1)), h: Math.ceil(Math.max(bb.y + bb.h, ...items.map(i => i.y + i.h), 1)) };
  }

  /** Static layer: one absolutely placed span per glyph. */
  function glyphLayer(rec, L, cls) {
    const layer = h('div', 'bm-gen ' + (cls || ''), rec.node);
    Object.assign(layer.style, { position: 'absolute', left: '0', top: '0', whiteSpace: 'pre' });
    if (L.font) layer.style.font = L.font;
    L.items.forEach(it => {
      if (it.ws) return;
      const s = h('span', null, layer); s.textContent = it.text;
      s.style.cssText = `position:absolute;left:0;top:0;transform:translate(${it.x}px,${it.y}px);transform-origin:0 0;` + (it.style || '') + (it.color ? `;color:${it.color}` : '');
      it.span = s;
    });
    return layer;
  }

  /** A morph between two layouts: kept glyphs glide (and rescale), removed ones fade and shrink, added ones grow in. */
  function buildMorph(rec, A, B) {
    const ia = A.items.filter(g => !g.ws), ib = B.items.filter(g => !g.ws);
    const pairs = matchKeys(ia.map(g => g.key), ib.map(g => g.key));
    const layer = h('div', 'bm-gen', rec.node);
    Object.assign(layer.style, { position: 'absolute', left: '0', top: '0', whiteSpace: 'pre' });
    if (B.font) layer.style.font = B.font;
    const items = [], usedA = new Set(), usedB = new Set();
    const span = (g, origin) => { const s = h('span', null, layer); s.textContent = g.text; s.style.cssText = `position:absolute;left:0;top:0;transform-origin:${origin};` + (g.style || '') + (g.color ? `;color:${g.color}` : ''); return s; };
    pairs.forEach(([i, j]) => { usedA.add(i); usedB.add(j); const a = ia[i], b = ib[j]; items.push({ kind: 'keep', a, b, s: a.fs && b.fs ? a.fs / b.fs : 1, n: span(b, '0 0'), na: a.color && b.color && a.color !== b.color ? span(a, '0 0') : null }); });
    ia.forEach((a, i) => { if (!usedA.has(i)) items.push({ kind: 'out', a, n: span(a, `${a.w / 2}px ${a.h / 2}px`) }); });
    ib.forEach((b, j) => { if (!usedB.has(j)) items.push({ kind: 'in', b, n: span(b, `${b.w / 2}px ${b.h / 2}px`) }); });
    // Added glyphs arrive in reading order, a little staggered.
    const ins = items.filter(x => x.kind === 'in'); ins.forEach((x, i) => (x.lag = ins.length > 1 ? i / (ins.length - 1) : 0));
    return { node: layer, items };
  }
  function renderMorph(M, e) {
    for (const it of M.items) {
      let x, y, s, o;
      if (it.kind === 'keep') {
        x = lerp(it.a.x, it.b.x, e); y = lerp(it.a.y, it.b.y, e); s = lerp(it.s, 1, e); o = 1;
        if (it.na) { setTr(it.na, `translate(${x.toFixed(2)}px,${y.toFixed(2)}px) scale(${(s / it.s * 1).toFixed(4)})`); setOp(it.na, 1 - e); o = e; }
      } else if (it.kind === 'out') {
        x = it.a.x; y = it.a.y; s = 1 - .3 * e; o = clamp(1 - e * 1.7, 0, 1);
      } else {
        const u = clamp((e - .25 - .3 * it.lag) / .45, 0, 1), k = ease('back.out(1.4)')(u);
        x = it.b.x; y = it.b.y; s = .4 + .6 * k; o = clamp(u * 1.6, 0, 1);
      }
      setTr(it.n, `translate(${x.toFixed(2)}px,${y.toFixed(2)}px) scale(${s.toFixed(4)})`); setOp(it.n, o);
    }
  }

  /** Write on a glyph span (manim's Write: outline drawn, then filled). u: 0…1 of this glyph's window. */
  function writeGlyph(s, u, sw) {
    const k = u <= 0 ? 'h' : u >= 1 ? 'd' : (u * 40 | 0);
    if (s._w === k) return; s._w = k;
    if (u <= 0) { s.style.visibility = 'hidden'; return; }
    s.style.visibility = '';
    if (u >= 1) { s.style.webkitTextFillColor = ''; s.style.webkitTextStroke = ''; s.style.clipPath = ''; return; }
    const draw = clamp(u / .6, 0, 1), fill = clamp((u - .45) / .55, 0, 1);
    s.style.webkitTextStroke = `${(sw * (1 - fill * .7)).toFixed(2)}px currentColor`;
    s.style.webkitTextFillColor = fill <= 0 ? 'transparent' : `color-mix(in srgb, currentColor ${(fill * 100).toFixed(1)}%, transparent)`;
    s.style.clipPath = draw < 1 ? `inset(-20% ${((1 - draw) * 100).toFixed(2)}% -20% -5%)` : '';
  }
  function writeWindow(a, n, i) {
    const s = a.start || 0, d = a.duration != null ? a.duration : Math.min(2.5, .6 + n * .04);
    const gd = n > 1 ? Math.min(d * .4, .7) : d, lag = n > 1 ? (d - gd) / (n - 1) : 0;
    return { s: s + i * lag, d: gd };
  }

  /** Glyph elements: states from transform animations, their layers and morphs. Called after animations are known. */
  function buildGlyphs(rec) {
    const def = rec.def, p = def.props || {};
    (rec.glyphNodes || []).forEach(n => n.remove()); rec.glyphNodes = [];
    const morphs = (animByEl[def.id] || []).filter(a => presetOf(a) === 'transform' && a.params && a.params.to != null).sort((a, b) => (a.start || 0) - (b.start || 0));
    const first = def.type === 'code' ? p.code : p.tex;
    const lay = v => def.type === 'code' ? layoutCode(rec, v) : layoutMath(rec, v);
    const states = [lay(first)].concat(morphs.map(a => lay(a.params.to)));
    const g = { states, layers: [], morphs: [], skels: [] };
    states.forEach(L => { g.layers.push(glyphLayer(rec, L)); if (L.skel) { g.skels.push(L.skel); rec.glyphNodes.push(L.skel); } });
    morphs.forEach((a, i) => g.morphs.push({ a, s: a.start || 0, d: a.duration != null ? a.duration : 1.2, M: buildMorph(rec, states[i], states[i + 1]) }));
    rec.glyphNodes.push(...g.layers, ...g.morphs.map(m => m.M.node));
    if (def.type === 'code') {
      if (!rec.bgNode) { rec.bgNode = h('div', 'bm-gen', rec.node); rec.bgNode.style.position = 'absolute'; rec.node.insertBefore(rec.bgNode, rec.node.firstChild); }
      const pal = states[0].pal;
      Object.assign(rec.bgNode.style, { left: '0', top: '0', background: p.bg === 'none' ? 'transparent' : color(p.bg || pal.bg), borderRadius: (p.radius != null ? p.radius : 18) + 'px', boxShadow: shadow(p.shadow) || 'none' });
      if (!rec.focusNode) { rec.focusNode = h('div', 'bm-gen', rec.node); rec.focusNode.style.position = 'absolute'; }
      rec.node.appendChild(rec.focusNode);
      const fc = color(p.focusColor || pal.focus);
      Object.assign(rec.focusNode.style, { left: '0', top: '0', border: `2px solid ${fc}`, background: `color-mix(in srgb, ${fc} 9%, transparent)`, borderRadius: '10px', opacity: 0, boxSizing: 'border-box' });
      g.lns = [];
      if (p.lineNumbers) states.forEach((L, i) => {
        const ln = h('div', 'bm-gen', rec.node); g.lns.push(ln); rec.glyphNodes.push(ln); ln.style.cssText = `position:absolute;left:0;top:0;font:${L.font};color:${L.pal.lineNo};text-align:right;width:${L.gutter + L.pad - L.size * .8}px;white-space:pre`;
        ln.textContent = Array.from({ length: L.lines }, (_, k) => k + 1).join('\n'); ln.style.transform = `translate(0px,${L.pad}px)`; ln.style.lineHeight = L.lh + 'px';
      });
      rec.focus = (animByEl[def.id] || []).filter(a => presetOf(a) === 'focus').sort((a, b) => (a.start || 0) - (b.start || 0));
    }
    rec.g = g;
  }

  function focusRange(L, lines) {
    if (lines == null) return null;
    const [a, b] = Array.isArray(lines) ? [lines[0], lines[lines.length - 1]] : [lines, lines];
    return { a, b, y0: L.pad + (a - 1) * L.lh, y1: L.pad + b * L.lh };
  }
  function focusAt(rec, L, t) {
    let prev = { r: null, dim: 1 }, cur = prev, e = 1;
    for (const f of rec.focus || []) {
      if (t < (f.start || 0)) break;
      const q = f.params || {}, lines = String(f.preset).toLowerCase() === 'unfocus' ? null : (q.lines != null ? q.lines : null);
      const next = { r: focusRange(L, lines), dim: lines == null ? 1 : (q.dim != null ? q.dim : .28) };
      prev = cur; cur = next; e = ease(f.ease || 'power3.inOut')(clamp((t - (f.start || 0)) / (f.duration != null ? f.duration : .6), 0, 1));
    }
    return { prev, cur, e };
  }

  function applyGlyphs(rec, p, t) {
    const g = rec.g; if (!g) return;
    let k = 0, active = null;
    for (const m of g.morphs) { if (t >= m.s + m.d) k++; else { if (t >= m.s) active = m; break; } }
    g.layers.forEach((L, i) => vis(L, !active && i === k));
    g.morphs.forEach(m => vis(m.M.node, m === active));
    let e = 0;
    if (active) { e = ease(active.a.ease || 'power2.inOut')(clamp((t - active.s) / active.d, 0, 1)); renderMorph(active.M, e); }
    const A = g.states[active ? g.morphs.indexOf(active) : k], B = active ? g.states[g.morphs.indexOf(active) + 1] : A;
    rec.autoW = lerp(A.w, B.w, e); rec.autoH = lerp(A.h, B.h, e);
    (g.lns || []).forEach((N, i) => {
      const ai = active ? g.morphs.indexOf(active) : k;
      const o = !active ? (i === k ? 1 : 0) : i === ai ? 1 - e : i === ai + 1 ? e : 0;
      vis(N, o > 0); setOp(N, o);
    });
    g.skels.forEach((S, i) => {
      const ai = active ? g.morphs.indexOf(active) : k;
      const o = !active ? (i === k ? 1 : 0) : i === ai ? clamp(1 - e * 1.8, 0, 1) : i === ai + 1 ? clamp(e * 1.8 - .8, 0, 1) : 0;
      vis(S, o > 0); setOp(S, o);
    });
    if (rec.bgNode) { const w = p.w || rec.autoW, hh = p.h || rec.autoH; const key = w.toFixed(1) + 'x' + hh.toFixed(1); if (rec.bgNode._k !== key) { rec.bgNode.style.width = w + 'px'; rec.bgNode.style.height = hh + 'px'; rec.bgNode._k = key; } }
    if (active) { if (rec.focusNode) setOp(rec.focusNode, 0); if (rec.bgNode) setOp(rec.bgNode, 1); return; }
    const L = g.states[k], spans = L.items.filter(it => it.span);
    // type-on (chars), write, focus — on the settled state's layer
    const chars = p.chars == null ? -1 : Math.round(p.chars);
    const writes = (animByEl[rec.def.id] || []).filter(a => presetOf(a) === 'write' || presetOf(a) === 'create');
    const wa = writes.find(a => k === 0 || (a.start || 0) >= (g.morphs[k - 1] || {}).s);
    const fs = (L.size || (p.size || 40)), sw = Math.max(.8, fs * .028);
    let fr = null;
    if (rec.focus && rec.focus.length && L.pad != null) fr = focusAt(rec, L, t);
    spans.forEach((it, i) => {
      const s = it.span;
      if (chars >= 0 && it.c0 != null) {
        const n = clamp(chars - it.c0, 0, it.text.length), txt = it.text.slice(0, n);
        if (s.textContent !== txt) s.textContent = txt;
      } else if (s.textContent !== it.text) s.textContent = it.text;
      if (wa) { const w = writeWindow(wa, spans.length, i); writeGlyph(s, (t - w.s) / w.d, sw); }
      if (fr) {
        const inR = r => !r || (it.line >= r.a && it.line <= r.b);
        const op = lerp(inR(fr.prev.r) ? 1 : fr.prev.dim, inR(fr.cur.r) ? 1 : fr.cur.dim, fr.e);
        setOp(s, op);
      }
    });
    const bgFade = wa ? clamp((t - (wa.start || 0)) / Math.max(.15, (wa.duration || 1.5) * .25), 0, 1) : 1;
    if (rec.bgNode) setOp(rec.bgNode, bgFade);
    if (g.lns && g.lns[k]) setOp(g.lns[k], bgFade);
    if (wa) g.skels.forEach(S => { const w = clamp((t - (wa.start || 0)) / (wa.duration || 1.5), 0, 1); S.style.clipPath = w >= 1 ? '' : `inset(-10% ${((1 - w) * 100).toFixed(2)}% -10% -2%)`; });
    if (rec.focusNode) {
      if (!fr || (!fr.cur.r && !fr.prev.r)) setOp(rec.focusNode, 0);
      else {
        const pr = fr.prev.r || fr.cur.r, cr = fr.cur.r || fr.prev.r;
        const y0 = lerp(pr.y0, cr.y0, fr.e), y1 = lerp(pr.y1, cr.y1, fr.e), o = lerp(fr.prev.r ? 1 : 0, fr.cur.r ? 1 : 0, fr.e);
        const x0 = L.pad + (L.gutter || 0) - 12, w = (p.w || rec.autoW) - x0 - L.pad + 12;
        setTr(rec.focusNode, `translate(${x0}px,${(y0 - 4).toFixed(2)}px)`);
        const key = `${w.toFixed(1)}x${(y1 - y0 + 8).toFixed(1)}`; if (rec.focusNode._k !== key) { rec.focusNode.style.width = w + 'px'; rec.focusNode.style.height = (y1 - y0 + 8) + 'px'; rec.focusNode._k = key; }
        setOp(rec.focusNode, o);
      }
    }
  }

  // ── Written plain text: a span per character, written like manim's Write.
  function applyTextWrite(rec, t) {
    const wa = (animByEl[rec.def.id] || []).find(a => presetOf(a) === 'write' || presetOf(a) === 'create'); if (!wa || !rec.chars) return;
    const sw = Math.max(.8, ((rec.def.props || {}).size || 24) * .03);
    rec.chars.forEach((s, i) => { const w = writeWindow(wa, rec.chars.length, i); writeGlyph(s, (t - w.s) / w.d, sw); });
  }

  // ── Axes and graphs
  function axesOf(rec) {
    const p = rec.def.props || {}, id = p.axes || rec.def.parent, a = id && els[id];
    return a && a.def.type === 'axes' ? a : null;
  }
  function axesMap(ap) {
    const [x0, x1] = ap.xRange || [-5, 5], [y0, y1] = ap.yRange || [-3, 3], w = ap.w || 800, hh = ap.h || 450;
    return { x: v => (v - x0) / (x1 - x0) * w, y: v => hh - (v - y0) / (y1 - y0) * hh, x0, x1, y0, y1, w, h: hh };
  }
  function buildAxes(rec, p) {
    const svg = document.createElementNS(SVGNS, 'svg'); svg.setAttribute('width', 1); svg.setAttribute('height', 1); svg.style.overflow = 'visible'; svg.style.position = 'absolute';
    rec.node.appendChild(svg); rec.svg = svg; rec.axisPaths = []; rec.axisLabels = [];
    const M = axesMap(p), col = color(p.stroke || p.color || '#444'), sw = p.strokeWidth || 3;
    const ax = M.y(clamp(0, M.y0, M.y1)), ay = M.x(clamp(0, M.x0, M.x1));
    const mk = (d, w, c, op) => { const q = document.createElementNS(SVGNS, 'path'); q.setAttribute('d', d); q.setAttribute('fill', 'none'); q.setAttribute('stroke', c); q.setAttribute('stroke-width', w); q.setAttribute('stroke-linecap', 'round'); if (op != null) q.setAttribute('opacity', op); svg.appendChild(q); return q; };
    if (p.grid) {
      const gs = [], [, , xs] = p.xRange || [0, 0, 1], [, , ys] = p.yRange || [0, 0, 1];
      if (xs > 0) for (let v = Math.ceil(M.x0 / xs) * xs; v <= M.x1 + 1e-9; v += xs) gs.push(`M ${M.x(v)} 0 V ${M.h}`);
      if (ys > 0) for (let v = Math.ceil(M.y0 / ys) * ys; v <= M.y1 + 1e-9; v += ys) gs.push(`M 0 ${M.y(v)} H ${M.w}`);
      rec.axisPaths.push(mk(gs.join(' '), 1, color(p.gridColor || col), .18));
    }
    const ext = p.arrows === false ? 0 : 18;
    rec.axisPaths.push(mk(`M 0 ${ax} H ${M.w + ext}`, sw, col), mk(`M ${ay} ${M.h} V ${-ext}`, sw, col));
    if (p.arrows !== false) {
      [[`M ${M.w + ext + 2} ${ax} l -14 -7 v 14 z`], [`M ${ay} ${-ext - 2} l -7 14 h 14 z`]].forEach(([d]) => { const q = mk(d, 0, col); q.setAttribute('fill', col); rec.axisLabels.push(q); });
    }
    const ticks = [], fs = p.labelSize || 20, lc = color(p.labelColor || col), lab = p.labels !== false;
    const addLabel = (x, y, txt, anchor) => { if (!lab) return; const tx = document.createElementNS(SVGNS, 'text'); tx.textContent = txt; tx.setAttribute('x', x); tx.setAttribute('y', y); tx.setAttribute('fill', lc); tx.setAttribute('font-size', fs); tx.setAttribute('font-family', font(p.font)); tx.setAttribute('text-anchor', anchor); svg.appendChild(tx); rec.axisLabels.push(tx); };
    const fmt = v => String(Math.round(v * 1000) / 1000);
    const [, , xs] = p.xRange || [0, 0, 1], [, , ys] = p.yRange || [0, 0, 1];
    if (p.ticks !== false && xs > 0) for (let v = Math.ceil(M.x0 / xs) * xs; v <= M.x1 + 1e-9; v += xs) { if (Math.abs(v) < 1e-9) continue; ticks.push(`M ${M.x(v)} ${ax - 8} V ${ax + 8}`); addLabel(M.x(v), ax + 12 + fs, fmt(v), 'middle'); }
    if (p.ticks !== false && ys > 0) for (let v = Math.ceil(M.y0 / ys) * ys; v <= M.y1 + 1e-9; v += ys) { if (Math.abs(v) < 1e-9) continue; ticks.push(`M ${ay - 8} ${M.y(v)} H ${ay + 8}`); addLabel(ay - 14, M.y(v) + fs * .35, fmt(v), 'end'); }
    if (ticks.length) rec.axisPaths.push(mk(ticks.join(' '), Math.max(2, sw * .7), col));
    if (p.xLabel) addLabel(M.w + ext, ax - 16, p.xLabel, 'end');
    if (p.yLabel) addLabel(ay + 16, -ext + fs * .4, p.yLabel, 'start');
    rec.axisPaths.forEach(q => (q._len = q.getTotalLength ? q.getTotalLength() : 0));
  }
  const FN_OK = /^(?:[\s\d.+\-*/^(),x<>=?:!&|%]|\b(?:sin|cos|tan|asin|acos|atan|atan2|sinh|cosh|tanh|exp|log|log2|log10|sqrt|cbrt|abs|floor|ceil|round|min|max|pow|sign|PI|E|pi|e)\b)*$/;
  function compileFn(src) {
    const s = String(src || '0');
    if (!FN_OK.test(s)) return () => NaN;
    const js = s.replace(/\^/g, '**').replace(/\b(sin|cos|tan|asin|acos|atan|atan2|sinh|cosh|tanh|exp|log|log2|log10|sqrt|cbrt|abs|floor|ceil|round|min|max|pow|sign)\b/g, 'Math.$1').replace(/\bpi\b|\bPI\b/g, 'Math.PI').replace(/\be\b|\bE\b/g, 'Math.E');
    try { const f = new Function('x', `"use strict"; return (${js});`); f(0); return f; } catch (e) { return () => NaN; }
  }
  function graphSamples(rec, fnSrc) {
    const p = rec.def.props || {}, A = axesOf(rec), M = axesMap(A ? A.def.props : p), f = compileFn(fnSrc);
    const [a, b] = p.xRange || [M.x0, M.x1], n = Math.max(8, p.samples || 240), ys = [];
    for (let i = 0; i <= n; i++) { const x = a + (b - a) * i / n; let y = f(x); ys.push(isFinite(y) ? y : NaN); }
    return { a, b, n, ys, M };
  }
  function graphD(G, ys) {
    let d = '', pen = false; const lo = G.M.y0 - (G.M.y1 - G.M.y0) * .5, hi = G.M.y1 + (G.M.y1 - G.M.y0) * .5;
    ys.forEach((y, i) => { if (!isFinite(y) || y < lo || y > hi) { pen = false; return; } const X = G.M.x(G.a + (G.b - G.a) * i / G.n).toFixed(2), Y = G.M.y(y).toFixed(2); d += (pen ? ' L ' : ' M ') + X + ' ' + Y; pen = true; });
    return d.trim();
  }
  function buildGraph(rec) {
    const p = rec.def.props || {};
    const morphs = (animByEl[rec.def.id] || []).filter(a => presetOf(a) === 'transform' && a.params && a.params.to != null).sort((a, b) => (a.start || 0) - (b.start || 0));
    const states = [graphSamples(rec, p.fn)].concat(morphs.map(a => graphSamples(rec, a.params.to)));
    rec.gs = { states, morphs: morphs.map(a => ({ a, s: a.start || 0, d: a.duration != null ? a.duration : 1.2 })) };
    rec.path.setAttribute('d', graphD(states[0], states[0].ys)); rec.len = rec.path.getTotalLength(); rec.cache = {};
    if (p.dot !== false && !rec.dot) { rec.dot = document.createElementNS(SVGNS, 'circle'); rec.svg.appendChild(rec.dot); }
    if (rec.dot) { rec.dot.setAttribute('r', (p.dot && p.dot.r) || 9); rec.dot.setAttribute('fill', color((p.dot && p.dot.color) || p.stroke || '#000')); }
  }
  function applyGraph(rec, p, t) {
    const G = rec.gs; if (!G) return;
    let k = 0, active = null;
    for (const m of G.morphs) { if (t >= m.s + m.d) k++; else { if (t >= m.s) active = m; break; } }
    let S = G.states[k], ys = S.ys;
    if (active) { const i = G.morphs.indexOf(active), e = ease(active.a.ease || 'power2.inOut')(clamp((t - active.s) / active.d, 0, 1)), B = G.states[i + 1]; S = G.states[i]; ys = S.ys.map((y, j) => lerp(y, B.ys[j], e)); }
    const d = graphD(S, ys);
    if (rec.cache.gd !== d) { rec.path.setAttribute('d', d); rec.len = rec.path.getTotalLength(); rec.cache.gd = d; rec.cache.da = rec.cache.off = null; }
    if (rec.dot) {
      const u = p.dotT;
      const tr = rec.tracks && rec.tracks.dotT;
      if (u == null || (tr ? t < tr[0][0] : rec.def.props.dotT == null)) { rec.dot.setAttribute('opacity', 0); return; }
      const fi = clamp(u, 0, 1) * S.n, i0 = Math.floor(fi), i1 = Math.min(S.n, i0 + 1), y = lerp(ys[i0], ys[i1], fi - i0);
      const X = S.M.x(S.a + (S.b - S.a) * clamp(u, 0, 1)), Y = S.M.y(y);
      if (isFinite(Y)) { rec.dot.setAttribute('cx', X.toFixed(2)); rec.dot.setAttribute('cy', Y.toFixed(2)); rec.dot.setAttribute('opacity', 1); } else rec.dot.setAttribute('opacity', 0);
    }
  }
  function applyAxes(rec, p) {
    const dr = clamp(p.draw == null ? 1 : p.draw, 0, 1), key = dr.toFixed(4);
    if (rec.cache.ad === key) return; rec.cache.ad = key;
    rec.axisPaths.forEach(q => { const L = q._len || 0; q.setAttribute('stroke-dasharray', `${L} ${L + 10}`); q.setAttribute('stroke-dashoffset', (L * (1 - dr)).toFixed(2)); });
    rec.axisLabels.forEach(q => q.setAttribute('opacity', clamp((dr - .6) / .4, 0, 1)));
  }

  // ── Path shape morph: both outlines resampled to the same number of points; closed shapes start where they match best.
  function samplePath(svg, d, n) {
    const q = document.createElementNS(SVGNS, 'path'); q.setAttribute('d', d); svg.appendChild(q);
    const L = q.getTotalLength(), pts = [];
    for (let i = 0; i < n; i++) { const pt = q.getPointAtLength(L * i / (n - 1)); pts.push([pt.x, pt.y]); }
    q.remove(); return pts;
  }
  function buildPathMorphs(rec) {
    const p = rec.def.props || {};
    const morphs = (animByEl[rec.def.id] || []).filter(a => presetOf(a) === 'transform' && a.params && typeof a.params.to === 'string').sort((a, b) => (a.start || 0) - (b.start || 0));
    if (!morphs.length || !p.d) { rec.pm = null; return; }
    const ds = [p.d].concat(morphs.map(a => a.params.to)), N = 160;
    rec.pm = morphs.map((a, i) => {
      const A = samplePath(rec.svg, ds[i], N); let B = samplePath(rec.svg, ds[i + 1], N);
      const closed = /z\s*$/i.test(ds[i]) && /z\s*$/i.test(ds[i + 1]);
      if (closed) { let best = 0, bd = Infinity; const ring = B.slice(0, N - 1); for (let o = 0; o < N - 1; o++) { let sum = 0; for (let j = 0; j < N - 1; j += 4) { const b = ring[(j + o) % (N - 1)]; sum += Math.hypot(A[j][0] - b[0], A[j][1] - b[1]); } if (sum < bd) { bd = sum; best = o; } } B = ring.map((_, j) => ring[(j + best) % (N - 1)]); B.push(B[0]); }
      return { a, s: a.start || 0, d: a.duration != null ? a.duration : 1.2, A, B, closed, from: ds[i], to: ds[i + 1] };
    });
  }
  function pathDAt(rec, t) {
    let d = rec.def.props.d;
    for (const m of rec.pm) {
      if (t >= m.s + m.d) { d = m.to; continue; }
      if (t < m.s) break;
      const e = ease(m.a.ease || 'power2.inOut')((t - m.s) / m.d);
      d = 'M ' + m.A.map((pt, i) => `${lerp(pt[0], m.B[i][0], e).toFixed(2)} ${lerp(pt[1], m.B[i][1], e).toFixed(2)}`).join(' L ') + (m.closed ? ' Z' : '');
      break;
    }
    return d;
  }

  // ── Create on a shape: its outline is drawn, then the fill comes up.
  function buildCreate(rec, a) {
    const p = rec.def.props || {}, w = p.w || 100, hh = p.h || 100, svg = document.createElementNS(SVGNS, 'svg');
    svg.setAttribute('width', w); svg.setAttribute('height', hh); svg.style.cssText = 'position:absolute;left:0;top:0;overflow:visible;pointer-events:none';
    const q = document.createElementNS(SVGNS, 'path'), r = p.shape === 'ellipse' ? null : Math.min(p.radius || 0, w / 2, hh / 2), sw = p.strokeWidth || 3;
    const d = p.shape === 'ellipse' ? `M ${w / 2} 0 A ${w / 2} ${hh / 2} 0 1 1 ${w / 2 - .01} 0 Z` : `M ${r} 0 H ${w - r} A ${r} ${r} 0 0 1 ${w} ${r} V ${hh - r} A ${r} ${r} 0 0 1 ${w - r} ${hh} H ${r} A ${r} ${r} 0 0 1 0 ${hh - r} V ${r} A ${r} ${r} 0 0 1 ${r} 0 Z`;
    q.setAttribute('d', d); q.setAttribute('fill', 'none'); q.setAttribute('stroke', color(a.params && a.params.color || p.stroke || '#000')); q.setAttribute('stroke-width', sw); q.setAttribute('pathLength', 1); q.setAttribute('stroke-linecap', 'round');
    svg.appendChild(q); rec.node.appendChild(svg); rec.gen.push(svg); a._create = q;
  }

  // ── Circumscribe: a frame drawn around the element that passes like a flash.
  function buildCircumscribe(rec, a) {
    const host = rec.node.parentNode, svg = document.createElementNS(SVGNS, 'svg');
    svg.setAttribute('width', 1); svg.setAttribute('height', 1); svg.style.cssText = 'position:absolute;left:0;top:0;overflow:visible;pointer-events:none';
    const q = document.createElementNS(SVGNS, 'path'), pr = a.params || {};
    q.setAttribute('fill', 'none'); q.setAttribute('stroke', color(pr.color || '#e8b931')); q.setAttribute('stroke-width', pr.width || 5); q.setAttribute('pathLength', 1); q.setAttribute('stroke-linecap', 'round'); q.setAttribute('stroke-dasharray', '0 1');
    svg.appendChild(q); host.appendChild(svg); svg.style.zIndex = ((rec.def.props || {}).z || 0) + 1; rec.gen.push(svg); a._circ = { svg, q };
  }
  function applyCircumscribe(rec, a, p, t) {
    const s = a.start || 0, d = a.duration != null ? a.duration : 1.2, u = (t - s) / d, C = a._circ;
    if (u <= 0 || u >= 1) { C.svg.style.display = 'none'; return; }
    C.svg.style.display = '';
    const pr = a.params || {}, buff = pr.buff != null ? pr.buff : 14;
    const w = p.w || rec.autoW || rec.node.offsetWidth, hh = p.h || rec.autoH || rec.node.offsetHeight, sc = p.scale != null ? p.scale : 1;
    const x = (p.x || 0) - (p.anchorX || 0) * w * sc - buff, y = (p.y || 0) - (p.anchorY || 0) * hh * sc - buff, W = w * sc + 2 * buff, H = hh * sc + 2 * buff;
    const key = [x, y, W, H].map(v => v.toFixed(1)).join(',');
    if (C.key !== key) {
      C.key = key;
      const r = pr.shape === 'circle' ? null : Math.min(12, W / 2, H / 2);
      C.q.setAttribute('d', pr.shape === 'circle' ? `M ${x + W / 2} ${y - H * .2} A ${W * .7} ${H * .7} 0 1 1 ${x + W / 2 - .01} ${y - H * .2} Z` :
        `M ${x + r} ${y} H ${x + W - r} A ${r} ${r} 0 0 1 ${x + W} ${y + r} V ${y + H - r} A ${r} ${r} 0 0 1 ${x + W - r} ${y + H} H ${x + r} A ${r} ${r} 0 0 1 ${x} ${y + H - r} V ${y + r} A ${r} ${r} 0 0 1 ${x + r} ${y} Z`);
    }
    const head = ease('power2.inOut')(clamp(u * 1.6, 0, 1)), tail = ease('power2.inOut')(clamp((u - .375) * 1.6, 0, 1));
    C.q.setAttribute('stroke-dasharray', `${Math.max(0, head - tail).toFixed(4)} 2`); C.q.setAttribute('stroke-dashoffset', (-tail).toFixed(4));
  }

  // ───────────────────────── camera
  let camShots = [];
  function prepareCamera() {
    const c = scene.camera || {};
    const init = Object.assign({ cx: scene.canvas.width / 2, cy: scene.canvas.height / 2, zoom: 1, roll: 0, tiltX: 0, tiltY: 0 }, c.initial || {});
    camShots = (c.shots || []).slice().sort((a, b) => a.start - b.start);
    let state = init;
    camShots.forEach(s => {
      s._from = state;
      let to = Object.assign({}, state, s.to || {});
      if (s.frame) to = Object.assign(to, frameTarget(s.frame));
      s._to = to; state = to;
    });
    camShots._init = init;
  }
  function frameTarget(f) {
    const { width: W, height: H } = scene.canvas;
    let x0 = Infinity, y0 = Infinity, x1 = -Infinity, y1 = -Infinity;
    (f.ids || []).forEach(id => { const b = worldBox(id); if (!b) return; x0 = Math.min(x0, b.x); y0 = Math.min(y0, b.y); x1 = Math.max(x1, b.x + b.w); y1 = Math.max(y1, b.y + b.h); });
    if (!isFinite(x0)) return {};
    const pad = f.padding || 0, sf = Object.assign({ top: 0, bottom: 0, left: 0, right: 0 }, f.safe || {});
    const bw = x1 - x0 + 2 * pad, bh = y1 - y0 + 2 * pad;
    const zoom = Math.min((W - sf.left - sf.right) / bw, (H - sf.top - sf.bottom) / bh, f.maxZoom || 4);
    const scx = sf.left + (W - sf.left - sf.right) / 2, scy = sf.top + (H - sf.top - sf.bottom) / 2;
    const cx = (x0 + x1) / 2 - (scx - W / 2) / zoom, cy = (y0 + y1) / 2 - (scy - H / 2) / zoom;
    return { cx, cy, zoom };
  }
  function worldBox(id) {
    // rest-pose bounds from base props (parents' offsets included; rotation ignored)
    const rec = els[id]; if (!rec) return null;
    let p = rec.def.props || {}, x = (p.x || 0) - (p.anchorX || 0) * (p.w || 0), y = (p.y || 0) - (p.anchorY || 0) * (p.h || 0);
    let w = p.w || 0, hh = p.h || 0;
    if (rec.def.type === 'path' && rec.path) { try { const b = rec.path.getBBox(); x += b.x; y += b.y; w = b.width; hh = b.height; } catch (e) { } }
    if (rec.def.type === 'text' && !w) { w = rec.node.offsetWidth; hh = rec.node.offsetHeight; }
    if ((rec.def.type === 'code' || rec.def.type === 'math') && !w) { w = rec.autoW || 0; hh = rec.autoH || 0; }
    let par = rec.def.parent && els[rec.def.parent];
    while (par) { const q = par.def.props || {}; x += (q.x || 0) - (q.anchorX || 0) * (q.w || 0); y += (q.y || 0) - (q.anchorY || 0) * (q.h || 0); par = par.def.parent && els[par.def.parent]; }
    return { x, y, w, h: hh };
  }
  function camAt(t) {
    let st = camShots._init;
    for (const s of camShots) {
      if (t < s.start) break;
      const k = s.duration > 0 ? clamp((t - s.start) / s.duration, 0, 1) : 1, e = ease(s.ease || 'power2.inOut')(k);
      const c = {}; ['cx', 'cy', 'zoom', 'roll', 'tiltX', 'tiltY'].forEach(q => c[q] = lerp(s._from[q] || 0, s._to[q] || 0, e));
      st = c;
    }
    st = Object.assign({}, st);
    ((scene.camera || {}).effects || []).forEach(fx => {
      const ts = t - fx.start;
      // a hand-held camera: slow, smooth wander (a few incommensurate sines) easing in and out over its span
      if (fx.type === 'handheld' && ts >= 0 && ts < (fx.duration != null ? fx.duration : 1e9)) {
        const d = fx.duration != null ? fx.duration : 1e9, k = clamp(ts / .8, 0, 1) * clamp((d - ts) / .8, 0, 1), sp = fx.speed || 1, a = (fx.amp != null ? fx.amp : 6) * k;
        st.cx += (Math.sin(t * .73 * sp) + .6 * Math.sin(t * 1.91 * sp + 1.3) + .3 * Math.sin(t * 3.7 * sp + .4)) * a / st.zoom;
        st.cy += (Math.sin(t * .61 * sp + 2.1) + .6 * Math.sin(t * 1.57 * sp + .7) + .3 * Math.sin(t * 3.1 * sp + 2.9)) * a * .8 / st.zoom;
        st.roll = (st.roll || 0) + (Math.sin(t * .47 * sp + .9) + .5 * Math.sin(t * 1.23 * sp)) * (fx.roll != null ? fx.roll : .3) * k;
      }
      if (fx.type === 'shake' && ts > 0 && ts < (fx.duration || .5)) { const d = Math.exp(-ts * 9); st.cx += Math.sin(ts * (fx.freq || 70)) * (fx.amp || 8) * d / st.zoom; st.cy += Math.cos(ts * (fx.freq || 70) * .8) * (fx.amp || 8) * .7 * d / st.zoom; }
    });
    return st;
  }
  function applyCam(t) {
    const { width: W, height: H } = scene.canvas;
    const c = camAt(t), c0 = camAt(t - 1 / (scene.canvas.fps || 60));
    world.style.transform = `translate(${W / 2}px,${H / 2}px) rotateX(${c.tiltX || 0}deg) rotateY(${c.tiltY || 0}deg) rotate(${c.roll || 0}deg) scale(${c.zoom}) translate(${-c.cx}px,${-c.cy}px)`;
    const mb = Object.assign({ enabled: true, strength: .32, zoomStrength: .1, max: 34 }, (scene.camera || {}).motionBlur || {});
    const vx = (c.cx - c0.cx) * c.zoom, vy = (c.cy - c0.cy) * c.zoom, vz = Math.abs(Math.log(c.zoom / c0.zoom)) * 900;
    const bx = clamp(Math.abs(vx) * mb.strength + vz * mb.zoomStrength, 0, mb.max), by = clamp(Math.abs(vy) * mb.strength + vz * mb.zoomStrength, 0, mb.max);
    // A host that plays live (an editor preview) can set `lite`: the blur filter is drawn without the GPU, so it's
    // left out while playing and kept for paused frames and renders.
    if (mb.enabled && !(api.lite && api.playing) && (bx > .6 || by > .6)) { blurNode.setAttribute('stdDeviation', `${bx.toFixed(2)} ${by.toFixed(2)}`); camEl.style.filter = 'url(#bm-mb)'; } else camEl.style.filter = 'none';
    const g = (scene.theme.background || {}).grid;
    if (grid && g) grid.style.opacity = clamp((c.zoom - (g.fadeBelowZoom || .35)) / .5, .25, 1);
    blobs.forEach(({ b, n }, i) => { n.style.transform = `translate(${b.x - c.cx * (b.parallax || 0) - b.r + Math.sin(t * .25 + i) * (b.drift || 0)}px,${b.y - c.cy * (b.parallax || 0) - b.r + Math.cos(t * .2 + i * 2) * (b.drift || 0) * .8}px)`; });
    if (grain) { const k = Math.floor(t * grain.fps); if (k !== grain.step) { grain.step = k; const r = x => { x = Math.sin(k * 12.9898 + x * 78.233) * 43758.5453; return x - Math.floor(x); }; grain.n.style.transform = `translate(${Math.round(r(1) * grain.T)}px,${Math.round(r(2) * grain.T)}px)`; } }
    api.camera = c;
  }

  function render(t) {
    curT = clamp(t, 0, scene.canvas.duration);
    for (const id of order) applyEl(els[id], curT);
    applyCam(curT);
    if (api.onTime) try { api.onTime(curT); } catch (e) { }
  }

  // ───────────────────────── public API
  async function load(src, opts = {}) {
    if (typeof src === 'string') { const r = await fetch(src); scene = await r.json(); base = opts.baseURL != null ? opts.baseURL : src.replace(/[^/]*$/, ''); }
    else { scene = JSON.parse(JSON.stringify(src)); base = opts.baseURL != null ? opts.baseURL : (base || ''); }
    if (base && !base.endsWith('/')) base += '/';
    els = {}; order = [];
    buildStage();
    await loadFonts();
    // build in an order where parents exist before children
    const defs = scene.elements || [], byId = {}; defs.forEach(d => (byId[d.id] = d));
    const done = new Set();
    const visit = d => { if (done.has(d.id)) return; if (d.parent && byId[d.parent]) visit(byId[d.parent]); done.add(d.id); order.push(d.id); };
    defs.forEach(visit);
    animByEl = {}; (scene.animations || []).forEach(a => { (animByEl[a.target] = animByEl[a.target] || []).push(a); });
    order.forEach(id => buildElement(byId[id]));
    if (defs.some(d => d.type === 'math') && window.katex) {
      // KaTeX's fonts load on first use; measure glyphs only once they're in
      await Promise.all(['KaTeX_Main', 'KaTeX_Math', 'KaTeX_AMS', 'KaTeX_Size1', 'KaTeX_Size2', 'KaTeX_Size3', 'KaTeX_Size4'].flatMap(f => ['20px', 'italic 20px', 'bold 20px'].map(s => document.fonts.load(`${s} ${f}`).catch(() => null))));
      await document.fonts.ready;
    }
    expand();
    await decodeAssets();
    prepareCamera();
    api.duration = scene.canvas.duration; api.fps = scene.canvas.fps; api.width = scene.canvas.width; api.height = scene.canvas.height;
    if (clock) clock.kill();
    clockProxy.t = 0;
    clock = gsap.timeline({ paused: true });
    clock.to(clockProxy, { t: scene.canvas.duration, duration: scene.canvas.duration, ease: 'none', onUpdate: () => render(clockProxy.t) });
    render(0);
    readyResolve();
  }
  const api = {
    apiVersion: 1,
    // 2: code, math, axes, graph; Write/Create/Transform/Indicate/Circumscribe, focus, trace; path fill and morph
    // 3: hand-held camera effect, vignette and grain, `lite` playback
    features: 3,
    ready,
    load,
    duration: 0, fps: 60, width: 0, height: 0, camera: null, lite: false,
    get time() { return curT; },
    get playing() { return !!clock && !clock.paused(); },
    seek(t) { if (!scene) return; if (clock) clock.pause(); clockProxy.t = t; if (clock) clock.time(clamp(t, 0, scene.canvas.duration), true); render(t); },
    play() { if (!clock) return; clock.time(curT >= scene.canvas.duration ? 0 : curT, true); clock.play(); },
    pause() { if (clock) clock.pause(); },
    getScene() { return scene; },
    getElementRect(id, space = 'screen') {
      const rec = els[id]; if (!rec) return null;
      const tgt = rec.def.type === 'path' || rec.def.type === 'graph' ? rec.path : rec.node;
      const r = tgt.getBoundingClientRect(), sr = stage.getBoundingClientRect();
      const x = (r.left - sr.left) / stageScale, y = (r.top - sr.top) / stageScale, w = r.width / stageScale, hh = r.height / stageScale;
      if (space === 'world' && layerOf(rec.def) === 'world') {
        const c = api.camera, W = scene.canvas.width, H = scene.canvas.height;
        return { x: (x - W / 2) / c.zoom + c.cx, y: (y - H / 2) / c.zoom + c.cy, w: w / c.zoom, h: hh / c.zoom };
      }
      return { x, y, w, h: hh };
    },
    elementAt(x, y) {
      const sr = stage.getBoundingClientRect();
      const list = document.elementsFromPoint(sr.left + x * stageScale, sr.top + y * stageScale);
      for (const n of list) { const e = n.closest && n.closest('.bm-el'); if (e && e.dataset.id && els[e.dataset.id]) return e.dataset.id; }
      return null;
    },
    setProps(id, props) {
      const rec = els[id]; if (!rec) return;
      const def = rec.def; def.props = Object.assign({}, def.props, props);
      const sd = scene.elements.find(e => e.id === id); if (sd) sd.props = def.props;
      const needsRebuild = ['text', 'sprite', 'image', 'code', 'math', 'axes', 'graph'].includes(def.type) || 'asset' in props || 'text' in props || 'spans' in props;
      if (needsRebuild) { buildElement(def); } else styleStatic(rec);
      rec.cache = {};
      expandFor(id); prepareCamera(); render(curT);
    },
    onTime: null,
  };
  window.boothMotion = api;
})();
