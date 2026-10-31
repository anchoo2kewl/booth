# Booth roadmap

Booth is one app with four modes on one shared core:

- **Booth**: voice any video against timed text (teleprompter, takes, punch-ins, cleanup).
- **Stage**: record screen, camera, mic and system audio, then polish automatically (smooth cursor, auto-zoom, styled frame, camera layouts).
- **Cutting Room**: edit on a timeline (cuts, speed, zoom and layout segments, annotations, cursor effects, captions).
- **Board**: make the picture as a motion document (diagram-directed scenes, go-draw sprites, manim-style code and math).

A project flows Stage → Cutting Room → Booth, but any project opens in any mode. Features used by more than one mode live in `Sources/Booth/Core` (see `docs/ARCHITECTURE.md`).

## Phase 0: core and generic Booth (done)
- Timeline / tracks / clips, media and capture sources, effects, compositor, export, transcription, undo, project store.
- Projects from any video; text typed, imported (.md, .srt/.vtt, .txt) or drafted from the video's audio; line start/finish from the playhead.
- Mode switcher; Stage and Cutting Room as plug-ins.

## Phase 1: capture (done; Core, used by Stage)
- Screen capture (display, window, region) with the **cursor left out of the video**; 60 fps; crash-safe fragmented files.
- Event log alongside: cursor position every display refresh, cursor image + hotspot, clicks, keys, scroll, frontmost window. Stored as JSON next to the media, so the cursor is redrawn later.
- Camera, mic (existing recorder and cleanup chain) and system audio as separate tracks, all on one host clock.
- Countdown, pause/resume, markers. Booth's teleprompter window stays visible to you but out of the recording.
- Stable code signing so screen-recording / input-monitoring permission survives rebuilds.

## Phase 2: compositor and Stage polish (done)
- GPU compositor shared by preview and export, deterministic (any frame renders the same when scrubbed or exported).
- Frame: background (gradients, solid, image, blur; our own wallpapers), padding, smooth rounded corners, shadow; output shapes 16:9, 1:1, 4:3, 9:16, 4:5.
- Cursor redraw: our own high-res cursor set, size, spring smoothing, shake removal, hide when idle or typing, click press.
- Auto-zoom from clicks (and typing), merged into segments; spring-driven camera that frames groups of activity and never shows past the screen edge.
- Camera overlay: position, size, shape, mirror; shrinks while zoomed; layout segments (overlay, camera only, screen only, side by side).
- Motion blur on screen and cursor.
- One-click "Look": background + frame + cursor + audio settings as a preset.

## Phase 3: Cutting Room (done)
- Timeline UI: tracks, split, trim, ripple delete, close gaps, speed (pitch kept), freeze/extend frame, markers, snapping, undo/redo.
- Zoom and layout segments editable as clips (add, drag, resize, level, target point).
- Annotations: text, arrows, boxes, highlight, blur/pixelate redaction; keystroke overlay; click effects and sounds; spotlight and magnifier; simple transitions (dissolve, fade through black, slide, zoom).

## Phase 4: shared finishing (done; in Booth, Stage and Cutting Room)
- Captions: transcript → SRT/VTT, burned-in captions with word highlight.
- Edit by transcript: delete words to cut, remove fillers and long pauses.
- Audio: leveler, fades, music with ducking under voice.
- Export presets: MP4 H.264/HEVC 720p/1080p/4K at 30/60, ProRes master, GIF, audio only.
- "Send to Booth": voice the edited video with the teleprompter.

## Phase 5: music (done)
- Generated beds per mood fitted to the project; Openverse library (CC0/PD, CC BY with credits); auto-balance against the voice, ducking, voice-band dip; mix report and listen; `music` MCP tool.

## Phase 6: Board and motion documents (done)
- `.boothmotion` documents hosted, edited and rendered in Booth; Board projects from go-draw diagrams or bundles; attach to a project that keeps its video.
- go-draw sprites with refresh; go-draw gained rect `cornerRadius` and filled polygon/path elements.
- manim-style motion in the player (code, math, axes/graph, morphs, Write/Create/Transform/Indicate/Circumscribe); `motion` MCP tool.

## Later
- A `manim` element rendered by the manim CLI into a cached transparent video when manim is installed.
- Faster motion renders (WebKit snapshots run at about 5 frames/s at 1080p on scenes with camera motion blur).
- First real recording on this Mac (needs Screen Recording, Input Monitoring, Camera and Microphone granted to Booth), and a click-through of every mode's UI.
- Camera background removal or blur; automatic blur of emails, keys and faces; colour looks; typing speed-up; window spotlight; slide markers.

## Out of scope
- Device mockups, phone/tablet recording, quizzes and interactivity, cloud sharing and accounts, asset stores, third-party wallpapers.
