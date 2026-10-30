# Booth — handoff (2026-10-30)

## State
- Three modes on one shared core: **Booth** (voice any video with timed lines), **Stage** (record screen/camera/mic/system audio with the cursor kept separate; auto-polish), **Cutting Room** (multi-track editing, annotations, transitions). Shared finishing: captions, edit by transcript, leveler/fades/ducked music, export sheet (H.264/HEVC/ProRes/GIF/audio). See `docs/ARCHITECTURE.md`, `docs/ROADMAP.md`, `docs/RECORDING_FORMAT.md`.
- Build: `scripts/build.sh release`; install: `scripts/bundle.sh` (signs with the Apple Development identity so privacy grants persist).
- Headless suites (all pass at 08e9f0b): `selftest <project> <dir>` (run on a copy: `BOOTH_PROJECTS_DIR=…`), `events-test`, `make-test-recording <dir>` + `stage-check <boothrec> <dir>`, `cut-test <dir>`, `finish-test <dir>`.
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
