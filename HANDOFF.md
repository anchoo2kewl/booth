# Booth — handoff (2026-10-22, session 4)

## State
- **Builds:** `scripts/build.sh release` → `.build/release/Booth` (~18 s). SwiftPM is broken on this machine (CLT 27's PackageDescription fails to link even a one-line package), so build with swiftc. `@State` is a macro whose plugin ships only with Xcode: use `LocalState` (`Views/BoothApp.swift`) + `@StateObject` instead.
- **Shell gotcha:** `cp` is aliased to `cp -i` and hangs non-interactive commands. Use `command cp -f`.
- **Scripts repo:** cloned to `~/exp/video-artifacts` (default scripts dir; override with `BOOTH_SCRIPTS_DIR` or the sidebar folder button).
- **Whisper:** `whisper-cli` (brew) + `~/Library/Application Support/Booth/models/ggml-base.en.bin`. Word ends are tightened against the audio envelope (`Transcriber.tighten`).
- **MCP smoke test passed:** `open_script ciso-ep1` + `check_fit` (reference transcribed, per-line fit returned).
- **App:** `scripts/bundle.sh` → ad-hoc signed `~/Applications/Booth.app` (com.anshumanbiswas.booth, mic usage string). MCP registered at user scope: `claude mcp add booth -s user -- ~/Applications/Booth.app/Contents/MacOS/Booth mcp`.
- **GUI launches:** script list loads, mic meter live. **Not yet run:** recording, punch-in sync, export (needs a human voice).
- `rm` is aliased to `rm -i` too: use `command rm -f`.

## Design
- Script `.md` → project at `~/Music/Booth/Projects/<script>/project.json` (edited lines, passes, words, referenceWords, measuredPace).
- Each recording is a `Pass` (full / line / words): a WAV plus the video-time range it replaces. `ProjectStore.renderComposite` lays the passes in order with 15 ms crossfades, so punches are non-destructive (toggle or delete them in the Takes list).
- Sync: `Recorder` stores the host time of the first sample; the player starts with `setRate(_:time:atHostTime:)` 0.3 s ahead. `pass.start = playFrom + (firstSampleHost − startAt)`.
- A word redub uses `ProjectStore.range(p, line:, words:)`: an LCS alignment of script words to whisper words, cut halfway into the neighbouring gaps (at most 120 ms away). While recording, the old take is muted under the range (audio mix volume ramp).
- The app polls project.json every second, so `edit_line` over MCP appears live in the teleprompter.
- MCP tools: list_scripts, open_script, get_project, check_fit, edit_line, transcribe, save_script, analyze, presets, process_and_export.

## Fit (done in session 3)
- Whisper sometimes puts a word wholly inside a pause (ciso-ep1: "you."/"There's" inside 19.3–20.3 s of digital silence). `Transcriber.snap` moves such words onto the nearest speech within 0.6 s. Line 4's reference went from 8.0 s to 6.74 s.
- `Project.pace` = measured take → reference read (`referencePace`) → 4.0. `paceSource` reports which one.
- `fit` estimates each line from its own reference timing × (original syll ÷ edited syll) × (reader pace ÷ reference pace), so the syllable heuristic's per-line bias cancels. Estimates get the same allowance as recorded reads (`lead` 0.15 s before the cue, `overrun` 0.05 s past the finish).
- ciso-ep1 now: only line 6 is over (0.1 s), and that's real: the reference voice starts it 0.4 s before the cue.

## Session 4
- Build was broken at the end of session 3: the `Array[safe:]` extension was missing, and `ProjectStore.range` timed out the type checker. Both fixed (`Script.swift` end; `Project.swift` range uses if/else). MCP smoke test passes again.
- Added README.md and `scripts/install-models.sh` (whisper-cpp, ggml model, deep-filter 0.5.6 into App Support). deep-filter is now installed here.
- First commit made (local only; no remote yet).

## Next, in order
1. Test the GUI by ear: open ciso-ep1, record a full pass, redub a line, redub 2–3 words, check the punch edges by ear, Process (try the DeepFilterNet enhancer), Export.
2. `gh repo create anchoo2kewl/booth --public --source . --push`: waiting on the user's go-ahead.
