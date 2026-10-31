# `.boothmotion` — editable motion document (format v1)

A `.boothmotion` bundle is a **folder** holding a motion-graphics video as data. A generic HTML player renders it
deterministically: any time `t` always gives the same frame. Booth loads the bundle in a WKWebView, calls the
player API to preview, scrub and edit, and renders frames by seeking. No Node is needed at play or render time.

```
my-video.boothmotion/
  scene.json            all editable content (this document)
  scene.schema.json     JSON Schema (draft 2020-12) for scene.json
  FORMAT.md             this file
  player/
    index.html          boots the player; loads ../scene.json unless the host calls load()
    player.js           the runtime (window.boothMotion)
    gsap.min.js         vendored GSAP 3 (easing + play clock)
    vendor/             (features 2) Prism (code tokens), KaTeX (TeX) with its fonts
  assets/
    sprites/*.svg       SVG sprites (e.g. exported from go-draw)
    fonts/*.woff2
```

Every path in `scene.json` is relative to the bundle root. Times are in **seconds**, distances in **canvas
pixels**, angles in **degrees**, opacity 0–1. Ids are stable strings, unique across the whole document.

## scene.json, top level

```jsonc
{
  "format": "boothmotion", "version": 1,
  "meta":   { "title": "...", "script": "path or id of the VO script", "notes": "..." },
  "canvas": { "width": 1920, "height": 1080, "fps": 60, "duration": 74.0 },
  "theme":  { "colors": {...}, "fonts": {...}, "background": {...}, "shadows": {...} },
  "assets": { "<assetId>": { "type": "svg", "src": "assets/sprites/x.svg", "width": 340, "height": 120, "pad": 20,
                             "source": { "tool": "go-draw", "id": "abc123", "url": "https://...", "title": "..." } } },
  "elements":   [ Element, ... ],
  "animations": [ Animation, ... ],
  "camera":     { "initial": CamState, "shots": [ Shot, ... ], "effects": [ ... ], "motionBlur": {...} },
  "beats":      [ { "id": "b1", "start": 0.5, "finish": 4.4, "line": 1, "label": "Title" }, ... ]
}
```

### theme

- `colors`: named colours (`"paper": "#f2f3ec"`). Any colour field in the document may be a theme key or a
  CSS colour (including gradients for shape fills).
- `fonts`: `{ "<key>": { "family": "Space Grotesk", "src": "assets/fonts/x.woff2", "weight": "300 700" } }`. A
  text's `font` is a key from here.
- `background`: `{ "color": "paper", "grid": { "spacing": 40, "dot": 1.3, "color": "rgba(...)", "fadeBelowZoom": 0.35 },
  "blobs": [ { "x", "y", "r", "color", "parallax": 0.1, "drift": 30 } ] }`. The grid lives in the world (it moves
  with the camera). Blobs are screen-space, with parallax against the camera. Features 3 adds a finish over
  everything: `"vignette": 0.5` (edge darkening, 0–1) and `"grain": { "opacity": 0.07, "fps": 12, "blend": "overlay" }`
  (film grain; a number is the opacity).
- `shadows`: named CSS box-shadows (`"card": "0 22px 50px -18px rgba(35,56,47,.25)"`).

### assets

`type: "svg"` (or `"image"`). `width`/`height` are the file's intrinsic size. `pad` is transparent padding
around the drawing inside the file (go-draw exports add 20 px), which the player strips so that an element's
`w`/`h` frame the drawing itself. `source` records where a sprite came from, so an editor can link back
(for go-draw: `https://draw.biswas.me/draw/<id>`).

## Elements

```jsonc
{ "id": "agent", "type": "sprite", "name": "Agent core", "parent": "grp-agent", "layer": "world",
  "props": { "x": 0, "y": 0, "w": 230, "h": 230, "anchorX": 0.5, "anchorY": 0.5,
             "rotation": 0, "scale": 1, "opacity": 1, "z": 10, "asset": "agentCore" } }
```

- `locked` (bool, editor only): the editor won't select it on the canvas or move it; players ignore it. Hiding is
  `props.visible: false`.
- `layer`: `"world"` (moved by the camera) or `"screen"` (fixed overlay, e.g. headlines and footnotes).
  Children inherit their parent's layer.
- `parent`: the id of a `group` (or any element). Child `x`/`y` are relative to the parent's origin. The parent's
  transform and opacity apply to its children.
- Common props: `x, y` (position of the anchor point), `w, h`, `anchorX, anchorY` (0–1, default 0 = top-left),
  `rotation`, `scale`, `scaleX`, `scaleY`, `rotateY` (3-D flip), `opacity`, `z` (stacking within the parent),
  `visible` (bool), `blur` (px), `clip` (bool: hide children outside this element's `w`×`h` box, e.g. a scrolling log).

| type | extra props |
|---|---|
| `text` | `text` (or `spans: [{text, color?, weight?}]`), `font`, `size`, `weight`, `color`, `align` (`left`/`center`/`right`; with `w` set, it aligns inside that box), `letterSpacing` (em), `lineHeight` (px), `uppercase`, `chars` (number of characters shown, for typing; −1 = all), `caret` (colour, a typing cursor) |
| `sprite` | `asset` |
| `shape` | `shape` (`rect`/`ellipse`), `fill`, `stroke`, `strokeWidth`, `radius`, `dash` ([on, off] → dashed border), `shadow` (theme key or CSS) |
| `path` | `d` (SVG path data, element-local coordinates), `stroke`, `strokeWidth`, `dash` ([on, off]), `cap`, `arrow` (bool, end arrowhead), `draw` (0–1 drawn fraction); features 2: `fill`, `fillOpacity` |
| `group` | none: a container whose children move with it |
| `image` | `src` |
| `code` | features 2: `code`, `lang`, `size` (28), `font` (theme key or CSS; default a monospace), `lineHeight`, `padding`, `lineNumbers`, `theme` (`dark`/`light`), `palette` (colours by token type), `bg` (`none` for no panel), `radius`, `focusColor`, `chars` (type-on). `w`/`h` default to the content. |
| `math` | features 2: `tex` (KaTeX), `size` (56), `color`, `display` (true). `w`/`h` default to the content. |
| `axes` | features 2: `w`, `h` (pixels), `xRange`, `yRange` ([min, max, step]), `stroke`, `strokeWidth`, `ticks`, `labels`, `labelSize`, `labelColor`, `grid`, `arrows`, `xLabel`, `yLabel`, `draw` |
| `graph` | features 2: `fn` (y of x: `sin(x)`, `0.5*x^2-1`; Math functions, `pi`, `e`), `axes` (default: its parent, which should be the axes), `xRange` ([a, b], default the axes'), `samples`, `stroke`, `strokeWidth`, `draw`, `dot` ({r, color} or false), `dotT` (0–1 across x: where the dot is) |

## Animations

An animation targets one element and is either explicit **tracks** or a named **preset** (which the player
expands into tracks or a per-frame effect). Both forms are editable.

```jsonc
{ "id": "a-agent-in", "target": "agent", "tracks": {
    "opacity": [[0.2, 0], [0.6, 1, "power2.out"]],
    "scale":   [[0.2, 0.2], [1.3, 1, "back.out(1.5)"]] } }
{ "id": "a-tag1", "target": "tag1", "preset": "pop-in", "start": 7.15, "duration": 0.8, "params": { "dx": -60 } }
```

**Tracks**: `prop → [[time, value, ease?], ...]`. The ease (any GSAP ease string, default `power2.inOut`)
shapes the segment *arriving* at that key. Before the first key a prop holds the first key's value; after the
last key, the last value. Keys from every animation on the same element and prop are merged by time.
Animatable props: `x, y, rotation, scale, scaleX, scaleY, rotateY, opacity, draw, chars, blur`, and (features 2) `dotT`.

**Presets** (`start`, `duration`, `ease`, `params`):

| preset | does | params (defaults) |
|---|---|---|
| `fade-in` / `fade-out` | opacity 0↔current | `to` |
| `pop-in` | scale + fade in, with optional offset/rotation | `from` 0.6, `dx`, `dy`, `rotate`, ease `back.out(1.6)` |
| `slide-in` / `slide-out` | move in from / out to an offset, with a fade | `dx`, `dy` |
| `move-to` | tween to absolute props | `x, y, scale, rotation, opacity` |
| `draw-on` / `draw-off` | path `draw` 0→1 / 1→0 | |
| `type-on` | text `chars` 0→length | |
| `words-in` / `words-out` | headline words rise through a line mask | `stagger` 0.055, `rise` 115 (% of line) |
| `swing` | rotation to an angle (gates, arms) | `to`, ease `bounce.out` |
| `stamp` | slam in: big → 1 with a tilt | `from` 2.6, `rotate` −6 |
| `pulse` | expanding ring around the element | `color`, `grow` 0.45, `width` 3 |
| `bump` | quick elastic scale bump | `amount` 0.06 |
| `shatter` | the element vanishes into fragments | `pieces` 18, `colors`, `spreadX` −320, `spreadY` 300, `seed` |
| `flow` | packets travel along a path | `count` 3, `speed` 0.55 (loops/s), `radius` 7, `color`, `until` |
| `drift` | constant velocity on a prop | `prop`, `velocity` (units/s) |
| `spin` | constant rotation | `speed` (deg/s) |
| `wobble` | sine rotation | `amp` 7, `freq` 3.2 |
| `shake` | positional shake that decays | `amp` 8, `freq` 60 |

**Features 2: manim-style presets.** Names are case-insensitive, so manim's own (`Write`, `Create`, `FadeIn`,
`Transform`, `Indicate`, `Circumscribe`) work as written. Everything is still a pure function of t.

| preset | does | params (defaults) |
|---|---|---|
| `write` | text, code and math: each glyph's outline is drawn, then filled, one after another (a code panel fades up first); paths, axes and graphs draw on (a path's fill comes up at the end) | |
| `create` | shapes: the outline draws round, then the fill comes up; paths, axes, graphs: draw on; text, code, math: as `write` | `color` (outline) |
| `fade-in` / `fade-out` | now also shift while fading (manim's `FadeIn(shift=…)`) | `dx`, `dy` |
| `transform` | morph to a next state, `params.to`: **code** (a token diff: kept tokens glide to their new place, removed ones fade and shrink, added ones grow in), **math** (TeX: matching symbols move, the rest fade), **graph** (`to` is the next f(x): the curve bends), **path** (`to` is the next `d`: both outlines are resampled and the closed ones aligned), other elements (`to` {x, y, scale, rotation, opacity}) | `to`; chain several for several states |
| `indicate` | scale up and back, tinted (text and math) or glowing | `scale` 1.2, `color` |
| `circumscribe` | a frame passes round the element like a flash | `color`, `buff` 14, `width` 5, `shape` (`rect`/`circle`) |
| `focus` / `unfocus` | code: a box glides to `lines` ([first, last] or one, 1-based) and the rest dims; `unfocus` clears it | `lines`, `dim` 0.28 |
| `trace` | graph: the dot runs along the curve | `from` 0, `to` 1 |

A player says what it supports in `boothMotion.features` (absent = 1; 3 adds the hand-held camera, vignette, grain
and `lite`). Booth gives a bundle its own newer player when an edit first uses a features-2 element or preset, and
when the Board editor opens a bundle whose player is older than Booth's; the API stays version 1.

## Kits

Shared looks and components across films (`use_kit`, `insert`, saving a film's element into a kit): see
`docs/KITS.md`. A text with `w` wraps at it (features 3; `wrap: false` keeps one line per `\n`). The `asset` op
adds or removes a scene asset: `{"op": "asset", "id": "inkSticky", "asset": {type, src, width, height}}`.

## Camera

The camera looks at the world layer. State: `cx, cy` (world point at screen centre), `zoom`, `roll`,
`tiltX`, `tiltY` (3-D tilt, degrees).

```jsonc
"camera": {
  "initial": { "cx": -560, "cy": -150, "zoom": 0.92 },
  "shots": [
    { "id": "s1", "start": 0, "duration": 4.3, "move": "push-in", "ease": "sine.inOut",
      "to": { "cx": -470, "cy": -120, "zoom": 1.08, "roll": -1 } },
    { "id": "s5", "start": 27.75, "duration": 0.8, "move": "pull-back", "ease": "power3.inOut",
      "frame": { "ids": ["fence", "qCard"], "padding": 60, "safe": { "top": 250, "bottom": 140, "left": 60, "right": 60 } } }
  ],
  "effects":    [ { "type": "handheld", "start": 0, "duration": 88, "amp": 5, "roll": 0.25, "speed": 1 },
                  { "type": "shake", "start": 55.4, "duration": 0.5, "amp": 9, "freq": 70 } ],
  "motionBlur": { "enabled": true, "strength": 0.32, "zoomStrength": 0.1, "max": 34 }
}
```

A shot interpolates from the camera state at its `start` to its target over `duration` with `ease`. Between
shots the camera holds. The target is either `to` (explicit; omitted fields keep their value) or `frame`: fit
the world bounding box of the listed element ids into the screen minus `safe` margins, plus `padding`, capped
at `maxZoom`. `move` is a label for editors (`push-in`, `pull-back`, `track`, `whip`, `crash-zoom`, `drift`,
`orbit`, `tilt`, `pen`); the motion comes from the target and the ease. Motion blur is directional and scales with
the camera's screen-space speed. Effects add on top of the shots: `shake` (a decaying jolt) and, features 3,
`handheld` (a slow smooth wander in `amp` screen pixels and `roll` degrees, easing in and out over its span).

## Beats

`beats` mark the voice-over windows (`start`, `finish`, optional script `line`, `label`, `vo`). They are
informational: editors show them on the timeline; the player ignores them.

## Player API (`window.boothMotion`, API version 1)

```ts
boothMotion.apiVersion            // 1
boothMotion.features              // 3 (2: code, math, axes/graph, manim-style presets; 3: handheld, finish, lite)
boothMotion.lite: boolean         // features 3: a live preview host sets it; motion blur (drawn without the GPU
                                  // in WebKit) is skipped while playing, kept for paused frames and renders
boothMotion.ready: Promise<void>  // resolves after the first successful load (fonts + sprites decoded)
boothMotion.load(scene: object | string /* URL */, opts?: { baseURL?: string }): Promise<void>
boothMotion.duration: number      // seconds
boothMotion.fps, width, height
boothMotion.time: number          // current time
boothMotion.seek(t: number): void // deterministic, synchronous render of time t
boothMotion.play(): void; boothMotion.pause(): void; boothMotion.playing: boolean
boothMotion.getElementRect(id, space?: 'screen' | 'world'): { x, y, w, h } | null
                                  // current axis-aligned bounds in canvas px (screen) or world units
boothMotion.setProps(id, props: object): void
                                  // merge into the element's base props, rebuild only that element,
                                  // re-expand its presets, re-render the current time
boothMotion.getScene(): object    // the live scene (with setProps edits applied)
boothMotion.elementAt(x, y): string | null   // topmost element id under a canvas point (hit test)
boothMotion.onTime: ((t) => void) | null     // called after each render
```

Stage: the player draws a `canvas.width × canvas.height` stage and scales it to fit the window
(letterboxed). `getElementRect` and `elementAt` always use canvas pixels. Booth renders frames by calling
`seek(n / fps)` and snapshotting the web view.

`index.html?scene=<url>` loads that scene; with no parameter it tries `../scene.json`. If it can't fetch (for
example `file://` in a sandbox), the host calls `load(sceneObject, { baseURL })`.

## Rules for authors

- Keep on-screen text short; the voice-over explains. Facts that must be seen (ids, counts, footnotes) are
  ordinary `text` elements, so they stay editable and verbatim.
- Keep ids stable: editors, comments and the VO script refer to them.
- Prefer presets. Use explicit tracks for bespoke motion.
