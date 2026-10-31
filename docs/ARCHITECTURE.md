# Booth architecture

Booth is one app with four modes that share one project model:

- **Booth** voices a video: a teleprompter over timed lines, full passes and punch-ins, fit checks, voice cleanup, export.
- **Stage** records the screen, camera and mic, and polishes the result.
- **Cutting Room** edits on a multi-track timeline.
- **Board** makes the picture itself: a motion document (`.boothmotion`) edited in Booth and rendered into the project.

The project list (by short name; Rename… changes the short name and title) is in the sidebar in every mode.

A project can be opened in any mode: Stage creates it, Cutting Room edits it, Booth voices it. Same project, same timeline.

```
Sources/Booth/
  Core/          shared model and services: every mode builds on these
  Views/         app shell (window, sidebar, mode switcher) and Booth mode's UI
  Model/         Booth's project store, lines, scripts, takes
  Audio/         CoreAudio recorder, DSP, voice chain, loudness, whisper
  Video/         Booth's passthrough export and audio sync
  MCP/           `Booth mcp`: tools over the same projects
  Stage/         Stage mode
  CuttingRoom/   Cutting Room mode
  Board/         Board mode: motion documents, go-draw diagrams and sprites
Resources/motion-player/   the .boothmotion HTML player (player.js, GSAP, vendor/ Prism + KaTeX)
```

## Layers

### 1. Project and timeline (`Core/Timeline.swift`, `Model/Project.swift`)

A **Project** is a folder under `~/Music/Booth/Projects/<id>/` (or `$BOOTH_PROJECTS_DIR`) with a `project.json`. Its
content is a **Timeline**:

- `sources: [MediaSource]`: the files it plays from.
- `tracks: [Track]`, bottom to top. A track has a `kind` (`video`, `audio`, `text`, `overlay`, `effect`), a `role` saying
  what it's for (`picture`, `voice`, `script`, `captions`, …), its `clips`, and optional track-wide `effects`.
- `duration`.

A **Clip** places part of a source on the timeline: `source`, `sourceIn`, `start`, `end` (stored as edges, not a
duration, so they never drift), `speed`, `enabled`, plus `text` for text clips, `params` for effect segments (zoom
scale, layout, …), and `effects`.

Rules every renderer follows:

- On a video track, later tracks draw over earlier ones.
- On an audio track, a later clip covers an earlier one where they overlap, with 15 ms crossfades at its edges.
- Times are timeline seconds unless a name says otherwise (`sourceIn`, `sourceTime(_:)`).

Booth reads and writes the timeline through a flat view on `Project`:

| Booth's view | Timeline |
|---|---|
| `videoPath`, `videoDuration` | the `picture` track's one clip and its source; `timeline.duration` |
| `passes` (takes) | the `voice` track; each take is a clip with `role` full/line/words, and its WAV is a relative source `passes/<file>` |
| `lines` | the `script` track; each line is a text clip carrying its number, text, the .md's text (`original`) and on-screen note |

`project.json` also keeps `videoPath`, `videoDuration`, `passes` and `lines` as plain keys. They're written on every
save and ignored on read when a `timeline` is present, so a Booth from before the timeline can still open a project.
Projects saved before the timeline existed are migrated on load.

Mode-specific settings that aren't timeline content (Stage's look, Cutting Room's view) go in
`project.documents[modeID]` as JSON: `project.document("stage", as: StageLook.self)` and `setDocument`.

### 2. Media and capture (`Core/MediaSource.swift`, `Core/Capture.swift`)

`MediaSource.probe(url, id:)` reads a file's kind, duration, tracks and picture size. Files the project owns are stored
as paths relative to the project folder.

A **CaptureSource** records one stream to a file. The contract is:

1. `start(writingTo:)` may return before data arrives.
2. `firstSampleHostTime` becomes the host-clock time (mach units) of the first sample or frame.
3. `stop()` finishes the file.

Streams line up by those host times. `CaptureClock.timelinePosition` places a capture on a timeline that started
playing at a known host time; that's how a Booth take recorded over the video lands exactly. `CaptureClock.offset`
aligns two captures made together, such as camera against screen.

Sources (`Core/Capture.swift`, `Core/Capture/`):

- `MicrophoneCapture` wraps Booth's CoreAudio `Recorder`.
- `ScreenCapture`: ScreenCaptureKit, a display / window / area, **cursor left out**, HEVC in a fragmented movie.
- `SystemAudioCapture`: ScreenCaptureKit audio (Booth's own sound excluded), AAC.
- `CameraCapture`: AVCaptureSession; its session can run first for a preview.
- `EventRecorder`: cursor position and image every display refresh, clicks / keys / scroll from a listen-only event
  tap, frontmost window changes. Positions are mapped to pixels of the screen video by `CaptureGeometry`.
- `PauseLedger`: pausing cuts the same span from every stream and from the events (streams drop samples inside a pause
  and subtract earlier paused time; the mic is trimmed after the fact).
- `CapturePermission` checks and requests the privacy grants; `CaptureExcluded` keeps a window out of every capture.

Stage's `StageRecorder` runs them together and writes a `.boothrec` folder (`docs/RECORDING_FORMAT.md`). On the
timeline a recording is a `.recording` source plus a source per stream; each clip made from it has
`params.recording` (the folder's source id) and `params.stream`, so a compositor can find the cursor and click events
for a screen clip. A project made from a recording has the screen as its `picture`; otherwise it goes on `stage.screen`.
Camera, mic and system audio go on `stage.camera`, `stage.mic` and `stage.system`, placed by their offsets (a stream
that began before the first screen frame starts at 0 and skips its lead-in; every stream ends with the recording).

### 3. Effects and parameters (`Core/Effects.swift`, `Core/Param.swift`)

- **AudioEffect**: buffer in, buffer out, offline, so it can look ahead (loudness measures the whole take first).
  `VoiceChainEffect(settings:)` is Booth's whole cleanup chain. `GainEffect` and `AudioEffectChain` are also provided.
- **VideoEffect**: CIImage in, CIImage out, stateless. It gets an `EffectContext`: timeline time, time since its
  clip started, render size, and its parameters.
- **EffectInstance** is how an effect is stored on a clip or track: `kind`, `enabled`, numeric `params` as
  `Param<Double>`, and other `values` as JSON. `VideoEffects.register(_:)` adds a kind. Unknown kinds are skipped, so
  newer projects still open in older builds.
- **Param<T>** is a constant or keyframes. Each keyframe's `Easing` shapes the move into it: linear, ease in/out/in-out,
  hold, cubic Bézier, or spring. `Double`, `Vec2` and `Rect` can be keyframed; add a type by conforming to
  `Interpolatable`.

### 4. Rendering, preview and export (`Core/Compositor.swift`, `Core/ExportService.swift`)

A **Compositor** says what the project looks and sounds like:

- `renderAudio(project, rate)` returns the mix for the whole timeline.
- `renderFrame(FrameRequest)` returns the picture at time t, given each visible video clip's frame (bottom to top).
- `passthroughVideo` is true when the picture is a source shown untouched.

| Compositor | Picture | Audio |
|---|---|---|
| `VoiceOverCompositor` (Booth) | passthrough, or for a project that needs rendering (a Stage recording, an edit with callouts, several picture tracks, effects or transitions) its `picture` compositor (`VoiceOverCompositor.forProject`) | the voice track's takes, mixed exactly as Booth always has |
| `StandardCompositor` | every visible video track, fitted, with clip and track effects | every unmuted audio track, summed |

`CompositionBuilder.build` turns a timeline into an `AVMutableComposition`, with one composition track per video track
and each clip placed at its time, speed applied. If the compositor isn't passthrough, it also attaches an
`AVVideoComposition` whose custom compositor (`TimelineVideoCompositing`) calls `renderFrame` for every frame. Preview
(`AVPlayerItem`) and export both play through that, so they render identically.

**ExportService** offers these presets:

- `passthrough`: the original picture copied, plus a new soundtrack (Booth's default).
- `h264`, `hevc`, `prores`: re-encoded through the compositor.
- `audioM4A`, `audioWAV`.

It takes a finished soundtrack, or renders one with the compositor. `renderSize` and `fps` set the picture for rendered presets.

### Stage polish (`Core/Spring.swift`, `Core/CursorTrack.swift`, `Core/AutoZoom.swift`, `Stage/Stage*.swift`)

Everything that moves is a pure function of time, so a frame renders the same whether it's played, scrubbed or
exported, in any order:

- **SpringSimulation** steps a spring (stiffness, damping, mass, overshoot clamp) toward a target that changes over
  time, in fixed 1 ms steps from time 0, caching a checkpoint every 0.25 s. Seeking costs at most 250 steps.
- **CursorTrack** (from the recording's `EventLog`): one-sample shakes dropped, a spring-smoothed path that aims a
  little ahead of the recording so it lands on clicks, hidden when idle or while typing, pressed on click, click
  rings. **CursorArt** draws Booth's own vector cursors for standard system cursors; others use the recorded PNG.
- **AutoZoom** makes zoom segments from clicks (−0.3 s … +2.5 s, merged within 2.5 s) and typing bursts.
  **ZoomFraming** groups the activity inside a segment into regions that fit the zoomed view; the camera aims at a
  region and holds until the action leaves it. Zoom segments are clips on the `zoom` effect track
  (`ZoomSegment(clip:)`), layout segments (overlay, camera only, screen only, side by side) on `layout`.
- **StageLook** is every style setting (background, padding, squircle corners, shadow, output shape and size, cursor,
  zoom feel, camera bubble, audio cleanup), stored in `documents["stage"]`; looks save and load as JSON presets.
- **StageScene** turns look + segments into per-frame geometry (screen rect, zoom, camera rect) through springs, and
  never lets a zoomed screen show past its own edge. **StageRenderer** draws it with Core Image: background (with
  depth and blur while zoomed), shadow, the masked screen with motion blur, click rings, the cursor with a trail, and
  the camera. **StageCompositor** plugs that into `CompositionBuilder`, so preview and export are the same code;
  its audio is the mic through the look's voice preset plus system audio.

### Editing (`Core/TimelineEdit.swift`, `Core/Transitions.swift`, `Core/Overlays.swift`, `CuttingRoom/`)

- **TimelineEdit** holds every edit as a pure function of a `Timeline`: split, trim (with or without ripple), delete and
  ripple delete, remove a range, close gaps, move with snapping (clip edges, markers, the playhead), speed
  (0.25–4×), freeze frame and extend frame, markers, enable/disable, separate audio. `AppState.updateTimeline` makes
  each one an undo step (`coalescing:` folds a dragged slider into one step).
- **Links.** Clips with the same `link` are edited together. A recording's screen, camera, mic and system audio share
  one, so splitting or speeding the picture does the same to its sound; pieces of a split keep a shared derived link.
- **Ripple** shifts what follows on the edited tracks, their linked tracks, and every text, overlay and timeline-clock
  effect track, so captions and callouts stay on their content. Locked tracks are never touched. When a range is
  removed (`removeRange`), media and caption clips split (their content is on their own clock, so each piece keeps its
  part); a callout, line or effect segment spanning the whole range shortens instead, so a line never shows twice and
  a callout doesn't animate out and back in at the cut.
- **Length.** The timeline is as long as its media (video and audio tracks). Callouts, lines and captions moved past
  the end don't lengthen it; a timeline with no media takes its length from whatever it holds.
- **Recording time.** A track with `clock == Track.sourceClock` holds times in seconds of the recording, not the
  timeline. Stage's zoom and layout segments live there, so they ride along with every cut and speed change. `TimeMap`
  (built from the picture track) converts both ways: `source(at:)`, `timeline(_:)` (every place a source moment
  plays, none if it was cut) and `ranges(source:_:)` (how a segment shows on the timeline). StageCompositor renders at
  recording time, so cursor, clicks and zooms stay on the frames they belong to. `StageProject.migrate` flags older
  projects' segment tracks (their times were already recording times) and links their streams.
- **Speed and freeze.** Video speed is `scaleTimeRange` in the composition; audio speed is time-stretched with its
  pitch kept (`TimeStretch`, AVAudioUnitTimePitch run offline), and previews set `audioTimePitchAlgorithm`. A frozen
  frame is a clip with `speed == Clip.freezeSpeed`: one source frame held; linked sound is silent under it.
- **Transitions** (dissolve, fade through black, slide, zoom) are stored on the incoming clip (`params.transition`).
  A track with transitions is laid on two composition tracks (A/B), each clip reaching past the cut by up to half the
  transition where its source has frames to spare, and the custom compositor mixes both frames.
- **Annotations** are clips on overlay tracks with an `Annotation` in `params.annotation`: text, arrow, box,
  highlight, blur, pixelate, and the cursor effects keystrokes, spotlight and magnifier. Position and opacity are
  `Param`s on the clip's clock (keyframable), with fade/scale/slide in and out. `Compositor.renderOverlays` draws them
  after the picture; StageCompositor passes the cursor's place on the output and recent keys from the events.
  Overlapping annotations go on separate tracks (`Overlays.freeTrackRole`).
- **Cutting Room** is the UI over all of it: the preview (Stage's compositor for recordings, the standard one
  otherwise; annotation and segment edits re-render without rebuilding the player), a timeline with filmstrips and
  waveforms (`MediaPreviews`), track mute/hide/lock, and an inspector per selection. Single keys (S, J/K/L, I/O, M,
  X, ⌫, ⇧⌫, ←/→, =/−) work while the timeline has focus, through a key-catching view, so they never reach a text field.


### Finishing (`Core/Captions.swift`, `CaptionRenderer.swift`, `TranscriptEdit.swift`, `Transcript.swift`, `AudioFinishing.swift`, `ExportEncoder.swift`, `FinishViews.swift`)

Shared by every mode. A project's choices live in `documents["finish"]` (`FinishSettings`: leveler, fades, music,
caption style and source, the last export settings), read leniently so fields added later don't break old projects.

- **Captions.** `Captions.segment(words, rules)` cuts timed words into captions: a break at each pause over
  `pauseBreak`, at sentence ends, at a comma once a caption is mostly full, and before it needs more than `maxLines`
  lines of `maxCharsPerLine` or runs past `maxDuration`. `Captions.fromLines` makes them from Booth's timed lines.
  They live on the `captions` track, one text clip each, with word times in the clip's params on the clip's own
  clock (`wordClock: "clip"`, read through `sourceIn` and `speed` like a media clip's source time), so every timeline
  edit (move, trim, split, ripple) carries the words along. Older projects stored timeline times and still read.
  (`Captions.read` / `Captions.write`). `Caption.setText` keeps timing: a word-for-word fix keeps each word's time, a
  rewrite spreads the new words across the caption. `Captions.srt` / `.vtt` write files.
- **Burned-in captions.** `CaptionRenderer.overlay(captions, style, at:t, size:)` draws the caption showing at t (the
  spoken word highlighted, faded at each end). `CaptionedCompositor(base:captions:style:)` puts that over any
  compositor's picture, which is how every mode burns captions in.
- **Edit by transcript.** Pure functions from words to `CutRange`s on the words' clock: `remove(indices:)` (a run of
  words and the pause after it), `fillers(rules)` (um/uh always; "like", "so", "you know"… only when set off by a
  pause or comma, or when whisper was unsure of them), `tightenPauses(longerThan:to:)`, `merge`, `map(t, through:)`.
  `Timeline.timelineRanges(for:through:)` turns source-clock cuts into timeline ranges (through `TimeMap`), and
  `Timeline.rippleDelete(ranges, except:)` removes them through the edit model above (`TimelineEdit.removeRange` on
  `rippleTracks`): linked streams cut together, callouts and lines shorten, captions keep their words, markers move.
  Source-clock tracks (Stage's zooms and layouts) are never shifted; they follow the picture through `TimeMap`. A
  transcript (`documents["transcript"]`) is on the picture's source clock (a Stage recording's clock, or the picture
  file's own for other projects), so it survives cuts; `Transcript.timelineWords` maps it to the timeline.
- **Loudness, one model in every mode.** Each source has its own cleanup (Booth's preset, Stage's mic cleanup), the
  mode's **Output loudness** is the one master target (Booth's slider, Stage's look), and finishing keeps the finished
  mix there. The leveler only evens out loud and quiet stretches; its target is internal, so it has no loudness knob.
- **Audio finishing.** `AudioFinishing.finish(voice, project:)` runs after the voice chain: an optional leveler (a
  slow gain toward a short-term target), the music bed (looped with crossfades, faded, ducked under the voice by
  `Ducker` from voice activity with attack, release and hold), fades, a return to the voice chain's loudness, and a
  −1 dBTP limiter.
- **Export.** `ExportService.export(job, settings:, to:)` takes an `ExportJob` (project, compositor, optional finished
  soundtrack, natural size and fps, captions and their style) and `ExportSettings` (format, size, fps, quality, GIF
  options, caption files, burn-in, filename template). Video goes through `AVAssetWriter` so bitrate (H.264) and
  quality (HEVC) are set, ProRes 422/HQ, GIF through ImageIO, audio as M4A, WAV or MP3 (via LAME when installed).
  Exporting is cancellable (cancel the task). `ExportSheet` / `ExportButton(make:)` is the UI.
- **Handoff.** `Handoff.sendToBooth(job, state:)` renders an H.264 into the exports folder and opens it in Booth with
  lines drafted from the transcript (or a transcription of the mix).

### Music (`Core/Music/`)

Background music for every mode, mixed by finishing.

- **Generator.** `MusicGenerator.render(MusicSpec)` → `StereoBuffer` (48 kHz). A spec is a mood (calm, uplifting,
  tech, warm, pulse) with optional tempo, key, mode, drums, an energy, a seed, an exact length, section starts and
  speech ranges. The mood picks a progression per seed; chords are voiced for the smallest movement; layers (detuned
  polyBLEP saw pad through an SVF low-pass and chorus, FM keys or a Karplus–Strong pluck, sine bass, arpeggio with a
  ping-pong echo, kick and shaker) each enter above their own energy threshold; the energy curve has a sparse intro,
  a swell into each section, a dip under speech and a thin tonic ending; a Freeverb-style stereo reverb; the master
  is −16 LUFS (`MusicLevels.integrated`, BS.1770 stereo) under −1 dBTP (linked limiter). Deterministic (SplitMix64
  seeded). `MusicGenerator.file(spec, in:)` caches the WAV by the spec's hash. `MusicAnalysis.of` stands in for
  listening: loudness, peaks, DC, clipping, octave balance, narrow resonances, clicks, the tail.
- **Library.** `Openverse.search` (CC0/PD by default, CC BY only when attribution is allowed, never NC/ND/SA, only
  formats AVFoundation decodes), `MusicLibrary.download` (into `~/Music/Booth/Library` or `$BOOTH_MUSIC_LIBRARY`, with
  a `.license.json` sidecar, kept only if it decodes), `MusicLibrary.index` (folders, duration, tempo, loudness, cached).
  `Project.credits` (`documents["credits"]`) holds attributions; `ExportService` writes `<name>.credits.txt`.
- **Mix.** `MusicSettings` (in the finish document): auto-balance with `bedDb` (bed vs the voice's speech-gated
  loudness, default −20 LU) or a fixed `gainDb`, a dip around 3 kHz (`voiceDipDb`), ducking (8 dB default), fades,
  start offset, loop (cut to whole bars when `bpm` is known), and the `generated` spec. `AudioFinishing.mix` makes the
  stereo `FinishedMix` (voice centred, music with its width) that every export uses (`finishStereo`);
  `AudioFinishing.finish` is the mono view of it. `MusicMix.report` measures the result (voice, bed, music under
  speech and in gaps, speech-band masking margin, true peak) and `MusicMix.preview(from:to:)` writes an AAC listen.
- **API.** `MusicAPI.call(action, args) -> [String: Any]` is the one entry point for the CLI (`Booth music …`) and an
  MCP tool: `search {query, allow_attribution?, n?, min?, max?}`, `library {folders?, n?}`, `generate {project?,
  mood, tempo, key, minor, seed, length, intensity, drums, sections}`, `add {project, source: "gen" | path |
  "openverse:<id>", allow_attribution?, bpm?}`, `mix {project, auto, bed, gain, duck, attack, release, hold, dip,
  fade_in, fade_out, offset, loop}`, `report {project}`, `preview {project, from, to}`, `credits {project}`,
  `remove {project}`. Results are small: lists as `cols` + `rows`, numbers to two decimals. The MCP `music` tool is
  exactly this (`{action, …args}`, the project defaulting to the latest), and the `edit` op `music{file | generate{…},
  bed_db, volume_db, dip_db, duck, duck_db, fade_in, fade_out, offset, loop, remove}` goes through `MusicMix.use` /
  `useGenerated` (setting `volume_db` turns auto-balance off).
- **UI.** `MusicSection` (inside `FinishAudioSection`): Make / Library / Search, the balance, ducking, dip and fades,
  **Check the Mix** and a 15 s **Listen**.

**Every mode uses it the same way.** Booth, Stage and Cutting Room each build an `ExportJob` with their compositor
for `ExportButton(make: { ExportModel(state:formats:makeJob:) })`, show `CaptionsSection` and `FinishAudioSection`,
and voice through `Handoff.sendToBooth`. Stage and Cutting Room show `TranscriptEditor` and apply its cuts as one
undoable step (`CuttingRoomModel.cutTranscript` / Stage's `applyCuts`, both through `Timeline.rippleDelete`).

### Board and motion documents (`Core/Motion*.swift`, `Core/GoDraw.swift`, `Core/Diagram*.swift`, `Board/`, `Resources/motion-player/`)

- **Format.** A `.boothmotion` folder: `scene.json` (canvas, theme, assets, elements, animations, camera, beats), its
  own copy of the player, sprites. `docs/MOTION.md` is the format; `docs/motion-scene.schema.json` the schema. The
  player (`window.boothMotion`, API v1) renders any time t deterministically (`seek(t)`), so preview, scrub and export
  agree. `features` says what a player supports: 2 adds code, math, axes/graph, path fill and morphs, and the
  manim-style presets. A bundle keeps its own player (old documents render as they did) until an edit first uses a
  features-2 element or preset, when `MotionDocument.upgradePlayer` gives it Booth's.
- **Host.** `MotionPlayer` loads a bundle in a `WKWebView` through a private URL scheme (`boothmotion://bundle/…`), and
  calls seek, setProps, getElementRect and elementAt; `MotionRender` snapshots frames into PNGs, contact sheets and
  H.264 movies offscreen.
- **Editing.** `MotionDocument` holds scene.json as plain JSON (nothing a newer player understands is lost) and edits
  it with small ops, all or nothing: `set`, `add` (optional `enter` preset at `at`), `remove`, `animate`, `key`,
  `unanimate`, `morph`, `shot`, `unshot`, `beat`, `canvas`, `theme`, `meta`, `camera` (`MotionDocument.swift`), and
  `move`, `resize`, `edit_key`, `unkey`, `edit_anim`, `ease`, `z`, `lock`, `hide`, `duplicate`, `group`, `ungroup`,
  `unbeat` (`MotionEdits.swift`). `set`/`move`/`resize` with `at` are auto-key: once the element has a key at or
  before that time, keyable props become keys there (a prop keyed for the first time holds its old value from the
  first key), and a resize becomes a scale key. `valueAt` reads keys back with GSAP's eases. A shot given a target
  (`to.cx/cy/zoom`) drops its element framing, and the other way round. The editor, the MCP tool and the CLI all
  use the same ops; `board-edit-test` checks every one, through the MCP too (outline, detail, undo/redo).
- **Projects.** `documents["board"]` (`BoardDocument`) points at `motion/<name>.boothmotion` in the project. Its
  render (`motion/render.mp4`) is the project's picture, re-rendered when scene.json's hash changes; with `keepVideo`
  (a document attached to a project that has its own video) the project's video stays the picture and Board's export
  uses the render through `BoardProject.pictureProject`.
- **Diagrams.** `GoDrawClient` (draw.biswas.me; token in `~/Library/Application Support/Booth/godraw.json`, 0600, or
  `BOOTH_GODRAW_TOKEN`), lenient go-draw/Excalidraw/SVG import (`Diagram`), a compact `DiagramSpec`, and
  `BoardDirector` (auto-direction: one camera shot per line) → `MotionFromDiagram` (elements, presets, camera, beats).
- **Sprites.** `MotionSprites` exports a drawing's SVG (`export.svg?bg=transparent&v=<revision>`, so a CDN can't serve
  an old one) into `assets/sprites/`, with the asset entry as its manifest (`source {tool, id, revision, url,
  title}`); `refresh` re-exports the ones whose drawing changed (elements keep their width, height follows the
  aspect). `sprite_create` writes a drawing from a shorthand element list (rect with `r` px corners, ellipse, diamond,
  text, arrow/line, poly, path) or a `DiagramSpec`.
- **manim-style motion** (player features 2, ideas from 3b1b/manim, MIT, rebuilt for the DOM): glyph layouts (code
  tokens from Prism, TeX characters from KaTeX with their fonts baked in) drawn as absolutely placed spans; Write
  outlines then fills each glyph in turn; a Transform pairs glyphs by an LCS of their text (plus equal leftovers, so
  moved tokens glide), fades and shrinks the removed and grows the added; TeX's skeleton (bars, roots) crossfades.
  Code focus is a box between line ranges with the rest dimmed. Graphs sample `fn` over the axes' range and morph
  by interpolating y; paths morph by resampling both outlines to 160 points (closed ones rotated to match).
- **Board mode** (`Board/BoardEditor.swift` model; `BoardCanvas`, `BoardTimeline`, `BoardInspector`, `BoardLibrary`):
  the player live. Canvas: click (⇧ adds), drag, resize and rotate handles, hover outline, double-click or Return
  edits text in place, arrows nudge (⇧ ×10), ⌫, ⌘D, ⌘C/⌘X/⌘V, ⌘G/⇧⌘G, `[` `]` order, K keys, Esc; locked
  elements are skipped. Auto-key (red dot) writes keys at the playhead; a prop that already has keys is always keyed.
  Free View shows the whole world through the editor's own camera (`MotionPlayer.editorJS`, installed beside any
  player through API v1's `onTime`) with the scene camera's frame to drag or scale, which sets the edited shot's
  target. Timeline: ruler, Lines (beats), Camera (shots) and element rows (groups and keyed props open), with
  draggable/stretchable bars and keys; zoom by slider, pinch or ⌘-scroll, pan sideways. Inspector: grouped
  sections, keys and presets with easing, the selected shot's framing, Set Shot to Current View, Frame Selection,
  layers with show/lock/order. Library (⇧⌘L): basics, the scene's assets and go-draw drawings with thumbnails,
  added at the middle of the view with an entrance (FadeIn by default) at the playhead. Every change is an op,
  pushed live with setProps when only props changed, else the scene reloads. Edits on disk (MCP, CLI) come in
  live (a 1 s check, or `board_reload` from the MCP right away); unsaved editor ops are replayed over them.
- **MCP** (`MCP/MotionTool.swift`): `motion` (outline, detail, ops incl. sprite ops, refresh, render, attach, open, new,
  redirect, diagrams); every ops call is one step for `undo` (`EditHistory` keeps `.scene.json` snapshots beside
  project ones); `look` on a Board project renders the scene live in a helper process (WebKit needs a run loop).

### 5. Shared services (`Core/Services.swift`)

- **TranscriptionService**: speech to words (whisper.cpp with tightened word edges), words to lines (a break at each
  pause or sentence end), and words to a captions track.
- **UndoStack<State>**: snapshot undo and redo. The app keeps one over the open project's timeline:
  `AppState.updateTimeline(name) { … }` makes any edit one undoable step. ⌘Z and ⇧⌘Z step through it; text fields keep
  their own undo while focused.
- **MediaLibrary**: `~/Movies/Booth/{Recordings,Exports}`.

### 6. Modes (`Core/Mode.swift`)

```swift
@MainActor protocol BoothMode {
    var id: String { get }
    var title: String { get }
    var systemImage: String { get }
    func makeView(_ state: AppState) -> AnyView          // the mode's main view
    func inspector(_ state: AppState) -> AnyView?        // optional extra panel
    var commands: [ModeCommand] { get }                  // shown in the Mode menu while active
    func prepare(_ project: inout Project)               // give a project this mode's tracks
}
```

Modes get the shared `AppState`, which holds:

- the project list and the open `project` (with its `timeline`)
- playback (`player`, `time`)
- `updateTimeline` and `undo`
- `newProject(video:title:lines:)`, which hands a finished video to Booth for voicing

`Modes.all` lists the modes in switcher order. ⌘1, ⌘2 and ⌘3 switch between them.

### 7. MCP and live control (`MCP/`, `Core/Control.swift`, `Views/ControlActions.swift`)

`Booth mcp` is a stdio MCP server over the same projects. It's designed around token cost:

- **Replies** are compact text, capped near 6 KB; longer lists end with `… N more: <tool> cursor=<i>`. Seeing is one JPEG per
  call (`LookSheet`): a contact sheet with burned-in times, or one frame or crop.
- **Understanding** comes from `SessionAnalysis`, computed once per project and cached in `<project>/.mcp/analysis.json`
  (keyed by the source files' paths, sizes and dates). It's on the picture's source clock and mapped through `TimeMap`
  when reported, so it stays right after cuts: segments at window changes (Stage events) and scene changes (share of
  changed cells between samples, local peaks ≥ 6%), split to ≤ 12 s; per segment the app/window, clicks, typing,
  shortcuts, scrolling and idle; OCR of one frame (Vision); speech spans from a VAD over the mic or the picture's sound.
- **Editing** is `edit` with a list of ops (`MCP/EditOps.swift`), applied to a copy through the shared edit model
  (`TimelineEdit`, transcript cuts, `Captions`, `AudioFinishing`, `StageLook`) and saved only if every op succeeds.
  `EditHistory` keeps the exact project.json from before each call in `.mcp/history/undo`, so `undo` is byte-for-byte
  and survives restarts.
- **Producing**: `render_preview` renders a trimmed copy at 360p while you wait; `export` and `send_to_booth` run as
  background jobs (`Produce`), polled with `job`; their last status is also written to `.mcp/jobs/`.

**Live control.** The app listens on a Unix domain socket, `~/Library/Application Support/Booth/control.sock`
(owner-only). A client writes one JSON line (`{"action": …}`) and reads one JSON line back. `ControlActions` runs each
request on the main actor: status, open_project, set_mode, play, pause, seek, board (the Board editor's selection,
shot, playhead, view, auto-key, timeline zoom, library; it opens the project in Board), board_reload, board_debug (the visible mode's own player, through
`Playheads`), select_line, open_teleprompter, record_start/pause/marker/stop. Recording requests report missing
permissions instead of raising system prompts. `app` in the MCP starts the app (`open -g`) if the socket isn't there.
Sockets ignore SIGPIPE, and a bare connect (the liveness probe) gets no reply.

## How to add…

**A mode.**
1. Make a folder (e.g. `Sources/Booth/Stage/`).
2. Implement `BoothMode`.
3. Add it to `Modes.all`.
4. In `prepare`, create the tracks the mode needs with `project.timeline.withTrack(role:kind:name:)`.
5. Keep the mode's own settings in `project.documents[id]`.

**A video effect.**
1. Write a `struct` that conforms to `VideoEffect`, with a unique `kind`.
2. Read its settings with `ctx.number("key", default)`, which is keyframable for free.
3. Call `VideoEffects.register(_:)` at launch.
4. Put an `EffectInstance(kind:)` on a clip or track. `StandardCompositor` (or your own compositor) applies it.

**An audio effect.** Conform to `AudioEffect`, then chain it with `AudioEffectChain`.

**A capture source.**
1. Conform to `CaptureSource`.
2. Set `firstSampleHostTime` from the first sample's host time (CoreAudio `mHostTime`, or
   `CMSampleBuffer` presentation time converted to the host clock).
3. Write to the URL you're given.

The recording then lines up with everything else through `CaptureClock`.

**A compositor.** Conform to `Compositor`. For a rendered picture, set `passthroughVideo` to false and draw in
`renderFrame`. Preview and export pick it up through `CompositionBuilder` and `ExportService`.

## Checking changes

Run `scripts/build.sh release`, then:

- **`Booth selftest <project> <out-dir>`** checks:
  - the voice track mix matches `composite.wav` sample for sample
  - params and easings
  - the `project.json` round trip
  - undo and redo over real line edits
  - an HEVC export through the custom compositor with a keyframed effect, checked by measuring frame brightness
  - WAV and M4A exports
- **`BOOTH_PROJECTS_DIR=<copy> Booth mcp`** runs the MCP tools against a copy of your projects.
- **`Booth make-test-recording <dir>`** writes a synthetic `.boothrec` (a fake desktop, scripted cursor, clicks,
  typing, a shake, a camera and a mic) and **`Booth stage-check <boothrec> <out-dir>`** checks Stage polish: the
  auto-zoom rules, cursor smoothing and hiding, frame determinism, zoom edges, layouts, and an export's duration, frame
  rate and size, and writes snapshot PNGs. `Booth render-frame <boothrec> <t> <out.png> [look]` and
  `Booth render-test <boothrec> <out> [look] [height] [fps] [h264|hevc|prores]` render single frames and exports.
- **`Booth cut-test <out-dir>`** edits a synthetic recording (split, ripple delete, 2×, freeze, annotations, a move
  with snapping, a dissolve) and checks lengths, that clicks, cursor and zooms stay on their frames, that undo
  restores the project byte for byte, the frame at a click against the unedited recording, blur, an export, and
  that 2× audio keeps its pitch. It writes snapshot PNGs and the edited project;
  `Booth render-cutting-room <project.json> <out.png> [clip id] [px/s]` draws the timeline and inspector for it.
- **`Booth finish-test <out-dir> [project]`** checks finishing: caption segmenting rules, SRT/VTT round trips and
  caption edits; filler and pause cuts and ripple delete; the leveler (loud/quiet spread) and ducking (depth, attack,
  release); every export preset's duration, frame rate, size and bitrate ordering, HEVC quality, GIF frames and loop,
  audio-only files with caption sidecars; burned captions (a frame PNG to look at) with music and the leveler; a
  Stage cut exported and compared frame-for-frame with the uncut recording; and, given a Booth project (on a copy),
  that project exported at 720p with its script burned in.
- **`Booth board-test <out-dir>`** (with `BOOTH_PROJECTS_DIR` set to a scratch folder) checks Board: a diagram spec →
  go-draw and back, auto-direction (a shot per line, every target framed, varied moves), a Board project rendered at
  60 fps with the scene's length, the generic motion checks, an edit marking the picture stale, a re-render, and a
  1080p60 export. **`Booth motion-test <bundle> <out-dir>`** checks any bundle (determinism, live and saved edits,
  render length); **`Booth board-edit-test <out-dir>`** checks every editing op (and the
  editor's live-edit rule, hit lists and Free View) and the same ops through `Booth mcp` with outline, detail and
  undo/redo; **`Booth motion-manim-test <out-dir>`** checks features 2 on a demo scene (Write on text, code and
  TeX, focus, code/TeX/graph/path morphs, Create, trace, Indicate, Circumscribe, determinism mid-morph, a live edit
  of a morphing element) and writes PNGs to look at.
- **`Booth music-test <out-dir> [projects-dir] [project]`** checks music: generator determinism, exact lengths,
  loudness and peaks, clean audio and an intro that builds, with one WAV per mood to listen to; the Openverse search
  (licence filtering, a CC BY download with its sidecar, refusal without attribution, the library index); and, on a
  copy of a project, auto-balance at −20 and −14 LU, ducking depth on a noise bed, the masking warning, an M4A export
  with music (length, stereo, credits file) and a 15 s preview.
