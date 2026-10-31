# Booth — handoff (2026-10-31)

## State
- Four modes on one shared core: **Booth** (voice any video with timed lines), **Stage** (record screen/camera/mic/system audio with the cursor kept separate; auto-polish), **Cutting Room** (multi-track editing, annotations, transitions), **Board** (motion documents). Shared finishing: captions, edit by transcript, leveler/fades/ducked music, export sheet (H.264/HEVC/ProRes/GIF/audio). See `docs/ARCHITECTURE.md`, `docs/ROADMAP.md`, `docs/RECORDING_FORMAT.md`.
- Build: `scripts/build.sh release`; install: `scripts/bundle.sh` (signs with the Apple Development identity so privacy grants persist).
- Headless suites (all pass at HEAD): `selftest <project> <dir>` (run on a copy: `BOOTH_PROJECTS_DIR=…`), `events-test`, `make-test-recording <dir>` + `stage-check <boothrec> <dir>`, `cut-test <dir>`, `finish-test <dir>`, `save-merge-test`, `music-test <dir> [projects] [project]`, `board-test <dir>` (~16 min), `motion-test <bundle> <dir>`, `motion-manim-test <dir>`. Iterate with `scripts/build.sh dev`.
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

## Done 2026-10-30 (night)
- Merged **music** and **Board** (motion documents, project list in every mode, rename). The `motion` MCP tool is finished (outline, batched ops incl. go-draw sprite ops and `morph`, one `undo` step per call, refresh, attach, render); `look` shows Board scenes live.
- **go-draw sprites**: Board editor "New Sprite in go-draw…" and "Import/Refresh from go-draw"; sprites keep {drawing id, revision} and refresh when the drawing changes. Token in `~/Library/Application Support/Booth/godraw.json` (0600). go-draw (`~/play/go-draw`, pushed, deployed) gained rect `cornerRadius` and filled `polygon`/`path` elements; existing drawings verified live.
- **manim-style motion** in the player (features 2; API still v1): code (Prism), math (KaTeX), axes/graph, path morph, Write/Create/FadeIn/Transform/Indicate/Circumscribe, focus, trace; in the editor and MCP. `motion-manim-test` checks it. Not done: the optional `manim` CLI element (manim isn't installed here).
- **ciso-ep1**: `~/exp/agent-risk-motion/ciso-ep1.boothmotion` attached to the real project (backup `project.json.bak-20261030-230304`); it keeps its video, 10 lines and 4 takes (`keepVideo`). Motion render `motion/render.mp4` (1080p60, 74 s); export with the voice in `~/Movies/Booth/Exports/ciso-ep1-motion-1080p60.mp4`, matching the 540p preview frame for frame by eye (PSNR 27–40 dB vs the Chrome-rendered preview).
- Fixed on the way: Diagram links from diamonds/ellipses; StageRenderer traps in checked builds; editor no longer rewrites scene.json on close; short names in the window title and Cutting Room menu.

## Notes
- Motion renders run ~3–5 frames/s at 1080p for scenes with camera motion blur (ep1: ~25 min). The editor preview can't be screenshotted from a terminal without Screen Recording permission (WebKit layers come out black); `app` action `board_debug` with `snapshot` writes what the player shows.
- Booth bundles keep their own player until an edit needs features 2 (then Booth's is copied in).
