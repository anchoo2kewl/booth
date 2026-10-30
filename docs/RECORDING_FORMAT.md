# Stage recording format (v1)

A Stage recording is a folder, `<project dir>/recordings/<id>.boothrec/`, written by the capture layer and read by the compositor. Each stream is its own file, so any of them can be re-processed or replaced later.

| File | Contents |
|---|---|
| `screen.mov` | Screen video, **cursor not drawn**. HEVC, native pixel size of the captured area, up to 60 fps, variable frame rate allowed (frames carry their own times). Fragmented so a crash keeps everything up to the last fragment. |
| `camera.mov` | Optional. Camera video, H.264/HEVC, its own native size and rate. |
| `mic.wav` | Optional. Mic, mono Float32 at the device rate (Booth's recorder). Raw: cleanup happens later. |
| `system.m4a` | Optional. System audio, stereo AAC 48 kHz. |
| `events.json` | Cursor, clicks, keys, scroll, windows (below). |
| `recording.json` | Manifest (below). |
| `cursors/<id>.png` | Each distinct cursor image seen, at its backing scale. |

## Clock

Every time in the folder is **seconds on the recording clock**: 0 is the host time of the first screen frame (`recording.json → clock.hostTimeZero`, mach host time in nanoseconds). Each file's first sample host time is stored in the manifest, so camera, mic and system audio are placed by `start = streamHostTime − hostTimeZero` (negative is allowed). Pause/resume removes the paused span from every stream and from events (the manifest lists the cuts it made in `pauses`, in wall time, for reference).

## Coordinates

Positions are in **pixels of `screen.mov`**, origin top-left, y down, as Double (sub-pixel). Points are converted with the display scale at capture time; events outside the captured area are kept (the cursor can leave a region or window), with their out-of-frame coordinates.

## recording.json

```json
{
  "version": 1,
  "id": "20261030-101500",
  "created": "2026-10-30T10:15:00Z",
  "source": { "kind": "display" | "window" | "region",
              "displayID": 1, "windowID": null, "app": null, "title": null,
              "rectPoints": [x, y, w, h],          // in global screen points
              "scale": 2.0, "pixelSize": [w, h] },
  "clock": { "hostTimeZero": 123456789000 },
  "duration": 42.6,
  "streams": {
    "screen": { "file": "screen.mov", "hostTimeStart": 123456789000, "fps": 60, "start": 0, "duration": 42.6 },
    "camera": { "file": "camera.mov", "hostTimeStart": 123456790000, "device": "FaceTime HD Camera" },
    "mic":    { "file": "mic.wav",    "hostTimeStart": 123456788000, "device": "SM57 / Scarlett 2i2" },
    "system": { "file": "system.m4a", "hostTimeStart": 123456789500 }
  },
  "markers": [ { "t": 12.3, "label": "" } ],          // on the recording clock
  "pauses": [ { "wallStart": "…", "wallEnd": "…" } ]
}
```

Each stream may also carry `start` (= `hostTimeStart − hostTimeZero` in seconds, so readers don't need host times) and `duration` (seconds, after pauses are cut). Both were added in v1 by the capture layer; readers should prefer them when present.

## events.json

Arrays of rows, each sorted by time `t`:

```json
{
  "version": 1,
  "moves":   [ [t, x, y, "cursorId"] ],              // sampled every display refresh while the cursor moves
  "clicks":  [ [t, x, y, "left"|"right"|"other", "down"|"up", clickCount] ],
  "keys":    [ [t, keyCode, "chars", ["cmd","shift","alt","ctrl","fn"], "down"|"up"] ],
  "scrolls": [ [t, x, y, dx, dy] ],
  "windows": [ [t, "bundleID", "app", "title", [x, y, w, h]] ],   // frontmost window changes, rect in pixels of screen.mov
  "cursors": { "cursorId": { "file": "cursors/arrow.png", "hotspot": [hx, hy], "size": [w, h], "system": "arrow" } }
}
```

- Cursor `hotspot` and `size` are in pixels of the PNG (drawn at 2× the cursor's point size). A cursor's id is its system name when recognised (`arrow`, `iBeam`, …), else `cursor`, `cursor-2`, ….
- `system` names a standard macOS cursor when one is recognised (arrow, iBeam, pointingHand, openHand, closedHand, resizeLeftRight, resizeUpDown, crosshair, …) so the compositor can draw its own high-resolution version. Otherwise the PNG is used.
- `moves` gets a row when the position or the cursor image changes, sampled every display refresh, plus one at each click.
- Clicks, keys and scrolls need Input Monitoring. Without it, clicks and scrolls still come from a global event monitor and `keys` stays empty.
- Keys in secure input fields are not recorded (`chars` empty, keyCode 0) when macOS reports secure input.

## Notes from the first readers (v1)

- **Placement on a timeline.** A stream that starts before the screen (negative `start`) is placed at timeline 0 with its lead-in skipped, and every stream ends with the recording. AVFoundation compositions can't hold media at negative times.
- **Cursors without a PNG.** A cursor with a `system` name may have `file: ""`; the compositor draws its own version. Readers must not assume every cursor has a PNG.
- **Recording time vs. timeline time.** Zoom and layout segments are stored in recording time (their tracks have `clock: "source"`) and mapped onto the timeline through the picture's clips (`TimeMap`), so cutting or speeding a recording in Cutting Room keeps them, the cursor and the clicks on the frames they belong to. A recording's streams are placed on the timeline as clips sharing one `link`, so edits keep them together.
