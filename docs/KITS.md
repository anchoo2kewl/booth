# Kits

A kit is what a set of films share: a look (colours, type, shadows, background, grain), camera defaults, sprites
and fonts as files, and **components**, a few elements (optionally animated) with `{{params}}` in their text, that
any film can insert. Kits extend other kits: a series kit builds on a personal one that any project can use.

```
~/Music/Booth/Kits/            (BOOTH_KITS_DIR overrides; may be a link to a repo, e.g. ~/exp/video-kits)
  house/                       the author's own style, for any project
    kit.json  fonts/  assets/  lib/  make.mjs
  ai-agent-lens/               the AI Agent Lens series; "extends": ["house"]
    kit.json  fonts/  assets/  make.mjs
```

## kit.json

```jsonc
{
  "format": "boothkit", "version": 1,
  "id": "ai-agent-lens", "name": "AI Agent Lens", "description": "…",
  "extends": ["house"],                                  // bases first; later kits win
  "theme":  { "colors": {…}, "fonts": { "heading": { "family": "…", "src": "fonts/x.woff2", "weight": "300 700" } },
              "shadows": {…}, "background": { "color": "paper", "grid": {…}, "blobs": […], "grain": 0.07, "vignette": 0.5 } },
  "camera": { "motionBlur": {…}, "effects": [ { "type": "handheld", "amp": 5, "roll": 0.25, "whole": true } ] },
  "assets": { "inkSticky": { "type": "svg", "src": "assets/ink-sticky.svg", "width": 272, "height": 251, "pad": 20,
                             "source": { "tool": "go-draw", "id": "…" } } },
  "components": [
    { "id": "sticky-note", "name": "Sticky note", "description": "…", "params": { "text": "a README" },
      "elements":   [ { "id": "root", "type": "group", "props": { "x": 0, "y": 0, … } },
                      { "id": "text", "type": "text", "parent": "root", "props": { "text": "{{text}}", … } } ],
      "animations": [ { "target": "root", "preset": "stamp", "start": 0, "duration": 0.45 } ] }
  ]
}
```

Paths are relative to the kit's folder. Element ids are local to the component (`root` is the one inserted at the
point you choose). Animation times are relative to when it's inserted. A whole-film camera effect (`whole: true`)
spans the film it's used in.

## Using kits

Two ops, expanded into plain ones (`theme`, `camera`, `meta`, `asset`, `add`, `animate`) before a document applies
them, so the editor, the MCP `motion` tool and the CLI share them and undo treats them like any edit:

```jsonc
{"op": "use_kit", "kit": "ai-agent-lens"}        // the kit's theme (kit wins), camera defaults; meta.kits notes it
{"op": "insert", "kit": "ai-agent-lens", "component": "control-card", "at": [x, y], "t": 3.2,
 "params": {"std": "SOC 2", "code": "CC7.1", "name": "Detection of changes"},
 "id": "ctl-2", "layer": "screen", "parent": "…", "enter": "pop-in"}   // enter only when it has no animations
```

Insert copies what the component needs into the film (`assets/kits/<kit>/…`) and adds theme keys the film lacks
(its own values are kept), so a film never depends on the kit afterwards. Ids are made unique (`sticky-note`,
`sticky-note-2`, children `sticky-note-2-text`).

Saving goes the other way: an element of a film, with everything inside it (and its animations, or not), becomes
a component; the sprites and fonts it uses are copied into the kit; `params` turn text into `{{params}}`.

- **Board editor:** Library (⇧⌘L) lists each kit's components (the film's kits first) and has **Use Kit**; the
  toolbar's tray button saves the selection to a kit.
- **MCP `motion`:** `kits` (list), ops `use_kit` / `insert`, `save_component{kit, element, id, name, params, animations}`.
- **CLI:** `Booth kit list | new | save | use | insert | test <dir>` (see `Board/KitCLI.swift`).

## Kits here

- **house**: chalk and the hand font, grain and vignette, a hand-held camera; components chalk-note, chalk-circle,
  chalk-underline, chalk-arrow, chalk-bracket, sticky-note, signature. `lib/signature.mjs` holds the generators
  (inked go-draw sprites, chalk marks) that scene builders import; `make.mjs` rewrites kit.json and keeps
  components saved into it from films.
- **ai-agent-lens** (extends house): the series' palette, type, stage; components agent, your-badge, shield, pills,
  resource/input/prompt/README/control/log/record cards, command chip, feed row, BLOCK stamp, audit row, service
  account card, headline, end card. `make.mjs <bundle>` rebuilds it from a finished episode with `Booth kit save`.
