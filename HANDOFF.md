# Booth — handoff (2026-10-30, late)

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

## Unmerged work (agents stopped at the user's request, 2026-10-30)
- **Board / motion documents** — branch `worktree-agent-a8e880252901cad06` (worktree in `.claude/worktrees/`): Booth hosts `.boothmotion` bundles (editor, export), project list in every mode, rename; merged main incl. the MCP; the `motion` MCP tool was in progress (3 uncommitted files in that worktree). Not built/tested by me; merge + run all suites before installing.
- **Music** — branch `worktree-agent-abceaf341e32925a8`: generator, Openverse library (CC0/PD; CC BY with credits), auto-balance/ducking/voice-band dip, mix report, `music` MCP tool, `music-test`. Committed; was re-merging main when stopped.
- **ep1 motion graphics** — `~/exp/agent-risk-motion` (git): editable bundle `ciso-ep1.boothmotion/` (scene.json, player, go-draw sprites), 540p preview in `renders/`; the final 1080p60 render was stopped mid-way (re-run its render tool).
- **go-draw** (`~/play/go-draw`): camera frames + outline API commit.

## Known bug (fixed)
- The app can overwrite MCP edits made while it's recording/busy: `persist()` / `ProjectStore.rebuild` save the in-memory copy without checking the file changed. Planned fix: 3-way JSON merge in `ProjectStore.save` against the last-read baseline (merge arrays by id/n), and adopt the merged result. This lost ciso-ep1's Oct-23 lines once; they were restored 2026-10-30.
- Fixed in 5e10cc0: three-way merge in `ProjectStore.save`; verify with `BOOTH_PROJECTS_DIR=<scratch> Booth save-merge-test`. The fixed build is not installed yet (run scripts/bundle.sh).
