# Booth — handoff (2026-10-31)

## State
- Four modes on one shared core: **Booth** (voice any video with timed lines), **Stage** (record screen/camera/mic/system audio with the cursor kept separate; auto-polish), **Cutting Room** (multi-track editing, annotations, transitions), **Board** (motion documents). Shared finishing: captions, edit by transcript, leveler/fades/ducked music, export sheet (H.264/HEVC/ProRes/GIF/audio). See `docs/ARCHITECTURE.md`, `docs/ROADMAP.md`, `docs/RECORDING_FORMAT.md`.
- Build: `scripts/build.sh release`; install: `scripts/bundle.sh` (signs with the Apple Development identity so privacy grants persist).
- Headless suites (all pass at HEAD): `selftest <project> <dir>` (run on a copy: `BOOTH_PROJECTS_DIR=…`), `events-test`, `make-test-recording <dir>` + `stage-check <boothrec> <dir>`, `cut-test <dir>`, `finish-test <dir>`, `save-merge-test`, `music-test <dir> [projects] [project]`, `board-test <dir>` (~16 min), `motion-test <bundle> <dir>`, `motion-manim-test <dir>`, `board-edit-test <dir>`. Iterate with `scripts/build.sh dev`.
- Research notes on the two reference apps (via REA, `~/exp/third_party/rea`; run with `fnm exec --using=24 npx -y rea-agents@latest`) are in `research/`, git-ignored. Never ship their names, code or assets.
- Toolchain quirks: SwiftPM broken on CLT 27 (use swiftc via build.sh); no `@State`/`@Observable` macros (use `LocalState`/`@StateObject`); `cp`/`rm` are interactive aliases (use `command cp -f`, `command rm -f`).
- A backup of the projects folder from before the core migration is in `~/Music/Booth/Projects-backup-*`.

## Needs the user
- Grant Booth Screen & System Audio Recording, Input Monitoring, Camera, Microphone; reopen. Then run a real capture: `open -n ~/Applications/Booth.app --args record-test 5 <out-dir> --camera --system-audio` and check `<out-dir>/result.json`.
- None of the new GUI (Stage record/polish, Cutting Room, export sheet, captions/transcript panels) has been clicked through yet.

## Next
1. Real recording test once permissions are granted; fix what it finds.
2. GUI walkthrough of all three modes with the user; polish rough edges.
3. ciso-ep1 script: the user is reading the third rewrite (natural-speech version); save to the .md when approved, then do episodes 2–8 in the same style.
4. Later items in docs/ROADMAP.md. Publishing to GitHub needs the user's go-ahead.

## Done 2026-10-31 (late night): mix as heard, master, studio sound, 4K
- **Music balance is what's heard**: `bedDb` (stored as `underVoiceDb`) is how far under the voice the music sits
  *while it speaks, after ducking* (default −12; the user found ~−10 balanced; the old pre-duck −15 was ~21 LU under).
  Older projects' `bedDb` isn't read (they get the default). Ducking also dips the music's speech band
  (`duck.speechBandDb`, 6 dB) so the music stays full without covering words.
- **Master** (`FinishSettings.masterLUFS`, −14): the finished mix's loudness (stereo, as heard); every export and
  Booth playback use it. Booth's bar has Voice⟷Music and Master sliders; the Finish panel has both plus "Make room
  for words". CLI/MCP `music mix bed= band= master=`.
- **Playback = export**: Booth plays the finished mix (previews/play-*.wav) built from whichever take is playing, so the
  balance follows the take (processed or raw) and the master level; recording and punch-ins still play the bare take.
- **Studio sound** (Audio/Studio.swift, on by default): the take's speech is EQ'd octave by octave toward a finished
  broadcast voice-over's balance (studio tone 80%), aimed at the result *after* compression and the limiter (both
  shift the balance; it measures, re-aims, up to 3 passes); warmth (gentle saturation, 30%); small room (25%, the user picked it by ear).
  `studio-test [take.wav…]` checks the measurement and the match and prints a take's balance against the target.
- Process guard: the stamp no longer includes EQ band ids (new every launch) and sorts keys, so "Processed ✓" holds
  across launches. Control/MCP `app process{preset?}` runs the app's own Process (with the user's plosive/studio choices).
- **Silence between words** (Audio/Gaps.swift, `gapSilence`, default 100%; 0% = untouched; Process panel slider):
  speech is found by its pitch (breaths and gulps have none), widened onto the word's consonants (crossing a stop's
  closure), measured after compression and applied last. `gap-test <dir> [take.wav] [preset]`: synthetic checks, and on
  a real take nothing at speaking level is turned down and whisper hears the same words (differences only count where
  audio near the word changed). On ciso-ep1: 31 gaps, 21 s silenced, loudest removed −38 dBFS.
- **4K pictures**: Board renders the film at the chosen resolution (toolbar menu 1080p/1440p/4K; `board resolution
  <project> 4k`); it's drawn at 4K, not enlarged. Changing it makes the picture stale. Render bitrate capped at 60 Mbps.
- ciso-ep1: the Shield is now AI Agent Shield's logo (kit assets shield-logo[-stop], shield-ripple[-stop]): blue
  shield-shaped ripples as actions pass, the shield turns red on the block.

## Done 2026-10-31 (night): music, lots of it
- 17 generated styles (12 new as recipes over the 5 arrangements: ambient, piano, cinematic, inspiring, corporate,
  playful, lo-fi, chill, synthwave, dark tech, suspense, newsroom).
- Sources: made here, your own files/folders, free search across Openverse, ccMixter (CC BY), Internet Archive
  netlabels (CC0/PD/BY), Jamendo (needs a client id: UserDefaults `jamendoClientID` or
  ~/Library/Application Support/Booth/jamendo.json) — never NC/ND/SA; and **YouTube**: any section (start + length)
  of a video's sound via yt-dlp, looped with an equal-power crossfade, credited with its link and times.
- New settings: loop just a section (`loopLength`), loop crossfade, where the music plays in the film
  (`startAt`/`endAt`), tone (high shelf), stereo width. MCP `music` and CLI take them (search provider=…, add
  youtube:<url> start= length=, mix loop_length crossfade start_at end_at tone width).
- Board has a Music button (the shared panel in a sheet); the panel has tabs Make / Yours / Free / YouTube.
- Booth plays back **with or without music** (toolbar toggle, remembered): the bed as it'll be mixed, ducked under the
  take, cached in previews/bed-*.wav. Recording never plays it.
- music-test: new option checks pass; "no masking at the default balance" fails on ciso-ep1's current takes with the
  old code too (it depends on the voice), so not from these changes.

## Done 2026-10-31 (evening): renders run in the app
- **Jobs** (`Core/Jobs.swift`, `Views/JobsView.swift`): picture renders are queued and run one at a time inside the
  app; exports are tracked too. Toolbar: a ring + "Rendering 45%" (+N queued); click for every job with progress,
  time left, cancel, Show in Finder, Clear Finished.
- `Booth board attach|adopt|render` no longer render in their own process (that process registered as Booth with
  macOS, so opening Booth just activated it): they do the file work, start the app hidden if needed, queue the
  render over the control socket and print its progress. `--inline` keeps the old in-process render (tests).
  Control/MCP `app`: render{project}, jobs{id?}, cancel_job{id}; MCP `motion render` queues in the app.
- Checked live: while a delegated render ran, `lsappinfo` showed one Booth (the app), and jobs reported progress and
  seconds left. Not yet seen by eye: the toolbar ring/popover (the user was recording; the test render was
  cancelled). A throwaway project `zz-render-test` is left in the projects folder to delete.

## Done 2026-10-31 (late): kits
- **Kits** (`Core/MotionKit.swift`, `docs/KITS.md`): shared looks and components across films, kits extend kits.
  Ops `use_kit` / `insert` expand into plain ops (+ new `asset` op); saving a film's element into a kit copies its
  sprites/fonts. Editor: Library lists kit components and has Use Kit; toolbar tray button = Save to Kit. MCP
  `motion`: `kits`, `save_component`, ops `use_kit`/`insert`. CLI `Booth kit list|new|save|use|insert|test`.
  `kit test` all pass. Text with `w` now wraps (player).
- Kits live in `~/exp/video-kits` (local git, linked as `~/Music/Booth/Kits`): **house** (the user's style, any
  project) and **ai-agent-lens** (series, extends house; rebuilt from ep1 with `make.mjs`). The ep1 builder now takes
  its theme from the kits (`agent-risk-motion/tools/kit.mjs`).
- ciso-ep1 VO lines rewritten (plain, a little witty, matched to the picture; `agent-risk-motion/v2/lines.json`),
  motion re-anchored to the new words; attached with `board attach … --picture --lines`.

## Done 2026-10-31 (afternoon): fit, playback speed, ciso-ep1 third cut
- **Fit**: the Board toolbar falls back to icons when the window is narrow and the canvas/inspector minimums came
  down, so the window no longer outgrows the screen and pushes the sidebar off its left edge (the user's screenshot).
- **Playback**: measured (JS ~2.5–3.5 ms a frame; the cost is drawing, not code, so a Rust rewrite wouldn't help).
  The editor's playhead lives in its own object (`BoardClock`), so playing redraws the playhead and time only, not
  the timeline's rows and inspector; motion blur (an SVG filter WebKit draws without the GPU) is skipped while
  playing live (`boothMotion.lite`, kept for paused frames and renders); background blobs lost their blur filter.
  Player features 3 (handheld camera, vignette, grain, lite); the editor upgrades a bundle's older player on open.
  `board_debug{eval}` evaluates an expression in the player (diagnostics).
- **ciso-ep1 third cut** (`agent-risk-motion` 34cbe2d): house style in `tools/signature.mjs` (see its header); 88 s;
  `tools/check-edges.mjs` finds anything the frame cuts in half during holds (now none). Attached to the project
  (backup `project.json.bak-20261031-v3attach`). The signature is a go-draw drawing ("Signature (redraw me with the
  pencil)"); the user can redraw it, then rerun `godraw-sprites-ink.mjs` and the builder.
- Tests at this point: board-edit-test, motion-test (all pass now, incl. the live-edit check), motion-manim-test.
- **Picture/lines fix**: a project with a timeline ignores the flat `videoPath`/`videoDuration`/`lines` in
  project.json, so the earlier hand edits to ciso-ep1 never took (Booth kept the 74 s video and old lines; the
  next save rewrote the flat fields). New `BoardProject.adopt`: `Booth board adopt <project> [--picture] [--lines]`
  (also `board attach … --picture --lines`, MCP `motion adopt{picture, lines}`) makes the render the picture and the
  beats the lines, through the model. ciso-ep1 now: picture motion/render.mp4 (88 s), lines 1–10 = the v2 text as
  unsaved edits against ciso-ep1.md (backups `project.json.bak-20261031-preadopt` etc.). Don't hand-edit project.json.

## Done 2026-10-31: Board editor made direct, and the MCP can do all of it
- **Canvas**: click/⇧-click select, drag move (live), resize handles (sprites keep aspect, ⇧ frees; text sides = wrap
  width, corners = font size), rotate handle (⇧ snaps 15°), hover outline, double-click/Return edits text, code or TeX
  in place, arrows nudge (⇧ ×10), ⌫, ⌘D, ⌘C/⌘X/⌘V, ⌘G/⇧⌘G, `[` `]` (⌘ = front/back), K keys, Esc. Locked
  elements are skipped.
- **Auto-key** toggle (red dot on the canvas and transport). A prop that already has keys is always keyed at the
  playhead (a base change under keys wouldn't show).
- **Timeline**: ruler scrub; rows for Lines (beats), Camera (shots) and elements (groups/keyed props expand,
  "Animated only" filter, eye/lock per row); drag/stretch preset bars, shots and beats (snap to playhead); drag,
  click, delete keys; zoom slider, pinch, ⌘/⌥-scroll; pan by sideways scroll.
- **Camera**: click a shot (timeline or inspector) to edit start/length/move/easing/target cx·cy·zoom·roll·tilts;
  Set Shot to Current View, Frame Selection; **Free View** (whole world, scene camera drawn as an orange frame to
  drag/scale → the shot's target, or the camera start with no shots). Done with an injected editor script over API
  v1 (`MotionPlayer.editorJS`); player.js is unchanged.
- **Library** (⇧⌘L): basics, scene assets, go-draw thumbnails; inserts at the middle of the view with an entrance
  (FadeIn default) at the playhead; "On screen" toggle.
- **Inspector**: grouped sections, keys list + selected key (time/value/easing), presets with easing, layers with
  show/lock/order, scene length.
- **Ops** (`Core/MotionEdits.swift`): move, resize, set/move/resize `at` (auto-key), edit_key, unkey, edit_anim, ease,
  z, lock, hide, duplicate, group, ungroup, unbeat, camera; add `enter`. MCP `motion` gained `detail{id}`; outline
  shows locked/hidden. MCP `app` gained `board{select, shot, seek, play, zoom, view, auto_key, library}` (replies with
  the editor's state) and `board_reload` (sent after every `motion ops`, so the open editor updates at once); UI
  saves (0.4 s) are what `outline` reads; unsaved UI ops are replayed over outside edits instead of overwriting them.
- Checked: `board-edit-test` (all ops, live-edit rule, hit lists, Free View, MCP ops/outline/detail/undo/redo),
  motion-manim-test, save-merge-test, board-test, motion-test (see Notes). The GUI was driven over the control socket
  in a dev build on a scratch copy (Free View, shot select, auto-key, zoom, outside edits shown live); mouse
  dragging itself hasn't been clicked through by a person yet.

## Done 2026-10-30 (night)
- Merged **music** and **Board** (motion documents, project list in every mode, rename). The `motion` MCP tool is finished (outline, batched ops incl. go-draw sprite ops and `morph`, one `undo` step per call, refresh, attach, render); `look` shows Board scenes live.
- **go-draw sprites**: Board editor "New Sprite in go-draw…" and "Import/Refresh from go-draw"; sprites keep {drawing id, revision} and refresh when the drawing changes. Token in `~/Library/Application Support/Booth/godraw.json` (0600). go-draw (`~/play/go-draw`, pushed, deployed) gained rect `cornerRadius` and filled `polygon`/`path` elements; existing drawings verified live.
- **manim-style motion** in the player (features 2; API still v1): code (Prism), math (KaTeX), axes/graph, path morph, Write/Create/FadeIn/Transform/Indicate/Circumscribe, focus, trace; in the editor and MCP. `motion-manim-test` checks it. Not done: the optional `manim` CLI element (manim isn't installed here).
- **ciso-ep1**: `~/exp/agent-risk-motion/ciso-ep1.boothmotion` attached to the real project (backup `project.json.bak-20261030-230304`); it keeps its video, 10 lines and 4 takes (`keepVideo`). Motion render `motion/render.mp4` (1080p60, 74 s); export with the voice in `~/Movies/Booth/Exports/ciso-ep1-motion-1080p60.mp4`, matching the 540p preview frame for frame by eye (PSNR 27–40 dB vs the Chrome-rendered preview).
- Fixed on the way: Diagram links from diamonds/ellipses; StageRenderer traps in checked builds; editor no longer rewrites scene.json on close; short names in the window title and Cutting Room menu.

## ciso-ep1 second cut (2026-10-31)
- `~/exp/agent-risk-motion/ciso-ep1-v2.boothmotion` (built by `tools/build-ep1-v2.mjs`; lines in `v2/lines.json`; dark go-draw sprites "ciso-ep1 v2 · …" via `tools/godraw-sprites-v2.mjs`). 86 s; motion timed to the words of each line at 4.3 syll/s.
- Attached to the real project (backup `project.json.bak-20261031-v2attach`): the render is now the picture (`keepVideo` false, 86 s), lines 1–10 hold the new text and windows. The old takes in `passes/` were read against the old cut; the user records fresh takes. Not yet saved to `video-artifacts/scripts/ciso-ep1.md` (waits for the user's OK).

## Notes
- `motion-test` on today's ciso-ep1 bundle (both the agent-risk-motion copy and the project's) fails one check, "live
  setProps edit changes the frame" (mean diff 0.00), with the build from before these changes too: the first text
  (agent-label) and shape (scrim-top) it edits don't visibly change the frame at its probe time. Every other check
  passes. Worth making the test pick a visible element.
- `board_debug{window: path.png}` writes the window's SwiftUI chrome (WebKit areas come out empty; `snapshot` has the
  picture). Screen captures from a terminal are black without Screen Recording permission.
- Motion renders run ~3–5 frames/s at 1080p for scenes with camera motion blur (ep1: ~25 min). The editor preview can't be screenshotted from a terminal without Screen Recording permission (WebKit layers come out black); `app` action `board_debug` with `snapshot` writes what the player shows.
- Booth bundles keep their own player until an edit needs features 2 (then Booth's is copied in).

## Done 2026-10-31 (night): stricter silence between words, 0.1.0 public
- Public repo github.com/anchoo2kewl/booth, pre-release v0.1.0 with `Booth-0.1.0-arm64.dmg` (`scripts/make-dmg.sh`,
  ad-hoc signed, Apple silicon, macOS 15+).
- Gaps (`Audio/Gaps.swift`): before a word the search no longer crosses quiet gaps (only contiguous sound within 28 dB,
  or a consonant burst within 18 dB across its closure), so the breath before a phrase goes; stretches without 30 ms
  of voiced sound within 20 dB of speech are dropped unless within 220 ms of real speech (voiced sighs, hums after a
  phrase); stretch ends trimmed to within 35 dB; 10 ms lookahead. ciso-ep1: nothing audible without a whisper word
  (before: four voiced breaths after the last line), 32.9 s silent. gap-test passes (220 words).
- `Processor.version` is part of the process stamp, so a chain change reprocesses takes ("already" no longer sticks).

- Music: "Upbeat drive" style; "Louder in pauses by" (pause=, default 3 dB). Keep in Library (`MusicKeep`, `music keep`,
  MCP keep{name,owner}): a generated bed is copied to ~/Music/Booth/Library/Made in Booth as tagged AAC (title, artist,
  © owner) with a licence sidecar (source "booth", no credit needed) and its spec. Owner: "Copyright of" in the Make
  panel / `music owner` (UserDefaults musicCopyrightOwner; set to "AI Agent Lens" here). ciso-ep1 uses drive seed 5,
  bed -6, band 3, pause 2; kept as "AI Agent Lens - Drive (Agent risk theme)".
