/* boothMotion player — renders a .boothmotion scene.json deterministically.  API version 1.
 * See ../FORMAT.md. Depends on GSAP 3 (gsap.parseEase + a paused timeline as the play clock). */
(function () {
  'use strict';
  const SVGNS = 'http://www.w3.org/2000/svg';
  const ANIM_PROPS = ['x', 'y', 'rotation', 'scale', 'scaleX', 'scaleY', 'rotateY', 'opacity', 'draw', 'chars', 'blur'];
  const clamp = (v, a, b) => Math.max(a, Math.min(b, v));
  const lerp = (a, b, p) => a + (b - a) * p;
  const easeCache = {};
  const ease = n => easeCache[n || 'power2.inOut'] || (easeCache[n || 'power2.inOut'] = gsap.parseEase(n || 'power2.inOut') || (p => p));
  const rngFrom = seed => { let s = (seed >>> 0) || 7; return () => (s = (s * 16807) % 2147483647) / 2147483647; };

  let scene = null, base = '', els = {}, order = [], animByEl = {}, effects = {}, stageScale = 1;
  let root, stage, bgLayer, camEl, world, grid, screenLayer, blurNode, blobs = [];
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
.bm-blob{position:absolute;border-radius:50%;filter:blur(60px);left:0;top:0}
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
    blobs = (bg.blobs || []).map(b => { const n = h('div', 'bm-blob', bgLayer); n.style.width = n.style.height = b.r * 2 + 'px'; n.style.background = `radial-gradient(circle, ${color(b.color)} 0%, rgba(0,0,0,0) 70%)`; return { b, n }; });
    grid = null;
    if (bg.grid) {
      grid = h('div', 'bm-el', world);
      const g = bg.grid, S = g.extent || 16000;
      Object.assign(grid.style, { left: -S / 2 + 'px', top: -S / 2 + 'px', width: S + 'px', height: S + 'px', backgroundImage: `radial-gradient(circle, ${color(g.color)} ${g.dot}px, transparent ${g.dot + .5}px)`, backgroundSize: `${g.spacing}px ${g.spacing}px`, backgroundPosition: `${S / 2 % g.spacing}px ${S / 2 % g.spacing}px` });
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
    } else if (def.type === 'path') {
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
    const wordsAnim = (animByEl[rec.def.id] || []).some(a => a.preset === 'words-in' || a.preset === 'words-out');
    const spans = p.spans || [{ text: p.text == null ? '' : String(p.text) }];
    if (wordsAnim) {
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
    } else if (def.type === 'shape') {
      const s = rec.inner;
      Object.assign(s.style, { width: w + 'px', height: hh + 'px', background: color(p.fill || 'transparent'), borderRadius: p.shape === 'ellipse' ? '50%' : (p.radius || 0) + 'px', boxShadow: shadow(p.shadow) || 'none', boxSizing: 'border-box' });
      if (p.stroke) s.style.border = `${p.strokeWidth || 1}px ${p.dash ? 'dashed' : 'solid'} ${color(p.stroke)}`; else s.style.border = 'none';
    } else if (def.type === 'path') {
      const pth = rec.path;
      pth.setAttribute('d', p.d || ''); pth.setAttribute('stroke', color(p.stroke || '#000')); pth.setAttribute('stroke-width', p.strokeWidth || 2);
      pth.setAttribute('stroke-linecap', p.cap || 'round'); pth.setAttribute('stroke-linejoin', 'round');
      rec.len = p.d ? pth.getTotalLength() : 0;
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
    const baseV = k => (p[k] != null ? p[k] : (k === 'opacity' || k === 'scale' ? 1 : (k === 'draw' ? 1 : (k === 'chars' ? -1 : 0))));
    (animByEl[id] || []).forEach(a => {
      if (a.tracks) for (const k in a.tracks) a.tracks[k].forEach(([t, v, e]) => push(k, t, v, e));
      if (!a.preset) return;
      const s = a.start || 0, d = a.duration != null ? a.duration : .6, q = a.params || {}, e2 = a.ease;
      switch (a.preset) {
        case 'fade-in': push('opacity', s, 0); push('opacity', s + d, q.to != null ? q.to : baseV('opacity'), e2 || 'power3.out'); break;
        case 'fade-out': push('opacity', s, q.from != null ? q.from : null); push('opacity', s + d, q.to || 0, e2 || 'power3.out'); break;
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
        case 'type-on': { const L = (p.spans ? p.spans.map(x => x.text).join('') : String(p.text || '')).length; push('chars', s, 0); push('chars', s + d, L, e2 || 'none'); push('chars', s + d + 1e-3, -1, 'none'); break; }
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
    fx.filter(a => a.preset === 'shatter').forEach(a => buildShatter(rec, a));
    fx.filter(a => a.preset === 'pulse').forEach(a => buildPulse(rec, a));
    fx.filter(a => a.preset === 'flow').forEach(a => buildFlow(rec, a));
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
      if (a.preset === 'drift') { if (t > s) p[q.prop || 'y'] = (p[q.prop || 'y'] || 0) + (Math.min(t, s + d) - s) * (q.velocity || 0); }
      else if (a.preset === 'spin') { if (t > s) p.rotation = (p.rotation || 0) + (Math.min(t, s + d) - s) * (q.speed || 4); }
      else if (a.preset === 'wobble') { if (t > s && t < s + d) { const k = clamp((t - s) / .4, 0, 1) * clamp((s + d - t) / .3, 0, 1); p.rotation = (p.rotation || 0) + Math.sin((t - s) * (q.freq || 3.2)) * (q.amp || 7) * k; } }
      else if (a.preset === 'bump') { if (t >= s && t < s + .6) p.scale = (p.scale == null ? 1 : p.scale) * (1 + (q.amount || .06) * Math.exp(-(t - s) * 7) * Math.cos((t - s) * 18)); }
      else if (a.preset === 'shake') { const ts = t - s; if (ts > 0 && ts < d) { const k = Math.exp(-ts * 9); p.x = (p.x || 0) + Math.sin(ts * (q.freq || 60)) * (q.amp || 8) * k; p.y = (p.y || 0) + Math.cos(ts * (q.freq || 60) * .8) * (q.amp || 8) * .7 * k; } }
      else if (a.preset === 'shatter') { if (t >= s) p.opacity = 0; }
    }
    return p;
  }
  function applyEl(rec, t) {
    const p = propsAt(rec, t), def = rec.def, n = rec.node;
    const w = p.w || 0, hh = p.h || 0, ax = p.anchorX || 0, ay = p.anchorY || 0;
    const sx = (p.scaleX != null ? p.scaleX : 1) * (p.scale != null ? p.scale : 1), sy = (p.scaleY != null ? p.scaleY : 1) * (p.scale != null ? p.scale : 1);
    const tr = `translate(${(p.x || 0) - ax * w}px,${(p.y || 0) - ay * hh}px)${p.rotateY ? ` rotateY(${p.rotateY}deg)` : ''}${p.rotation ? ` rotate(${p.rotation}deg)` : ''}${sx !== 1 || sy !== 1 ? ` scale(${sx},${sy})` : ''}`;
    if (rec.cache.tr !== tr) { n.style.transform = tr; rec.cache.tr = tr; }
    const org = `${ax * w}px ${ay * hh}px`; if (rec.cache.org !== org) { n.style.transformOrigin = org; rec.cache.org = org; }
    const op = p.visible === false ? 0 : clamp(p.opacity == null ? 1 : p.opacity, 0, 1);
    if (rec.cache.op !== op) { n.style.opacity = op; n.style.visibility = op <= 0.001 ? 'hidden' : 'visible'; rec.cache.op = op; }
    const bl = p.blur ? `blur(${p.blur}px)` : ''; if (rec.cache.bl !== bl) { n.style.filter = bl; rec.cache.bl = bl; }
    if (def.type === 'path' && rec.len) {
      const L = rec.len, dr = clamp(p.draw == null ? 1 : p.draw, 0, 1);
      if (rec.dash) {
        // dashed path drawn on: dash pattern truncated at the drawn length
        const [on, off] = rec.dash; const parts = []; let acc = 0, drawn = L * dr;
        while (acc < drawn) { const seg = Math.min(on, drawn - acc); parts.push(seg); acc += seg; if (acc >= drawn) break; parts.push(off); acc += off; }
        parts.push(L + 10);
        const da = (parts.length % 2 ? parts.concat([0]) : parts).join(' ');
        if (rec.cache.da !== da) { rec.path.setAttribute('stroke-dasharray', dr >= 1 ? `${on} ${off}` : da); rec.cache.da = da; }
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
      if (a.preset === 'pulse' && a._ring) {
        const d = a.duration || .9, k = (t - s) / d;
        if (k < 0 || k >= 1) a._ring.style.opacity = 0; else { const e = ease('power3.out')(k); a._ring.style.opacity = (q.opacity || .85) * (1 - e); a._ring.style.transform = `scale(${1 + (q.grow || .45) * e})`; }
      } else if (a.preset === 'flow' && a._dots) {
        const until = q.until != null ? q.until : 1e9, on = clamp(Math.min((t - s) / .4, (until - t) / .4), 0, 1) * (p.opacity == null ? 1 : 1);
        a._dots.forEach((c, i) => {
          const ph = (((t - s) * (q.speed || .55) + i / a._dots.length) % 1 + 1) % 1;
          const pt = rec.path.getPointAtLength(ph * rec.len);
          c.setAttribute('cx', pt.x); c.setAttribute('cy', pt.y);
          c.setAttribute('opacity', t < s ? 0 : on * Math.min(1, ph * 6, (1 - ph) * 6));
        });
      } else if (a.preset === 'shatter' && a._frags) {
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
      const ins = (animByEl[def.id] || []).filter(a => a.preset === 'words-in'), outs = (animByEl[def.id] || []).filter(a => a.preset === 'words-out');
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
    if (mb.enabled && (bx > .6 || by > .6)) { blurNode.setAttribute('stdDeviation', `${bx.toFixed(2)} ${by.toFixed(2)}`); camEl.style.filter = 'url(#bm-mb)'; } else camEl.style.filter = 'none';
    const g = (scene.theme.background || {}).grid;
    if (grid && g) grid.style.opacity = clamp((c.zoom - (g.fadeBelowZoom || .35)) / .5, .25, 1);
    blobs.forEach(({ b, n }, i) => { n.style.transform = `translate(${b.x - c.cx * (b.parallax || 0) - b.r + Math.sin(t * .25 + i) * (b.drift || 0)}px,${b.y - c.cy * (b.parallax || 0) - b.r + Math.cos(t * .2 + i * 2) * (b.drift || 0) * .8}px)`; });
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
    ready,
    load,
    duration: 0, fps: 60, width: 0, height: 0, camera: null,
    get time() { return curT; },
    get playing() { return !!clock && !clock.paused(); },
    seek(t) { if (!scene) return; if (clock) clock.pause(); clockProxy.t = t; if (clock) clock.time(clamp(t, 0, scene.canvas.duration), true); render(t); },
    play() { if (!clock) return; clock.time(curT >= scene.canvas.duration ? 0 : curT, true); clock.play(); },
    pause() { if (clock) clock.pause(); },
    getScene() { return scene; },
    getElementRect(id, space = 'screen') {
      const rec = els[id]; if (!rec) return null;
      const tgt = rec.def.type === 'path' ? rec.path : rec.node;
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
      const needsRebuild = def.type === 'text' || def.type === 'sprite' || def.type === 'image' || 'asset' in props || 'text' in props || 'spans' in props;
      if (needsRebuild) { buildElement(def); } else styleStatic(rec);
      rec.cache = {};
      expandFor(id); prepareCamera(); render(curT);
    },
    onTime: null,
  };
  window.boothMotion = api;
})();
