# Booth

A macOS app for recording voice-overs onto silent videos from timed scripts. Booth shows a teleprompter in time with the video, records full passes, single lines, or just a few words, then cleans up the audio and muxes it back onto the video.

It also runs as an MCP server, so Claude (or another MCP client) can check whether each line fits its slot and tighten the ones that run long while you read.

## Scripts

A script is a Markdown file with a link to the video and a table of timed lines:

```markdown
- **Record over:** [`ep1.mp4`](../videos/ep1.mp4), the silent cut.
- **Reference read:** [`ep1-vo.mp4`](../videos/ep1-vo.mp4), optional: a guide read used to estimate pace.

| # | Start | Finish by | On screen | Read |
|---|---|---|---|---|
| 1 | 0:00.5 | 0:04.4 | Title | It follows orders. The question is whose. |
| 2 | 0:05.0 | 0:11.8 | Know  | Four controls you already answer for. |
```

Columns are found by header, so order and extra columns don't matter; `#` and `Read` are required. Scripts are read from `~/exp/video-artifacts` by default; set `BOOTH_SCRIPTS_DIR` or use the folder button in the sidebar to change that.

## How it works

- **Projects** live in `~/Music/Booth/Projects/<script>/project.json`: edited lines, recorded passes, word timings, measured pace. The script `.md` is only rewritten when you ask (`save_script`).
- **Punch-ins are non-destructive.** Each recording is a pass (full, line, or words) covering a range of video time. Passes are laid down in order with 15 ms crossfades; toggle or delete them in the Takes list.
- **Word redubs** align the script to whisper's word timings and cut halfway into the silences either side, so a fix of two or three words drops in cleanly.
- **Sync** starts the player at a host time 0.3 s ahead and places each take from the host time of its first sample.
- **Fit** estimates each line's read time from the reference read for that line, scaled by syllables changed and by your measured pace.
- **Processing chain:** optional DeepFilterNet enhancer, high-pass, denoise, gate, EQ, de-ess, compression, loudness normalisation (LUFS), and a lookahead limiter. Presets: SM57, Podcast, Broadcast, Clean only, Raw.

## Build

Requires macOS 15 on Apple silicon and the Command Line Tools.

```sh
scripts/build.sh release        # .build/release/Booth
scripts/bundle.sh               # ad-hoc signed ~/Applications/Booth.app
scripts/install-models.sh       # whisper-cli, the base.en model, deep-filter
```

`build.sh` calls `swiftc` directly, because SwiftPM's manifest linking is broken on Command Line Tools 27. `Package.swift` works where SwiftPM is healthy.

## MCP

```sh
claude mcp add booth -s user -- ~/Applications/Booth.app/Contents/MacOS/Booth mcp
```

Tools: `list_scripts`, `open_script`, `get_project`, `check_fit`, `edit_line`, `transcribe`, `save_script`, `analyze`, `presets`, `process_and_export`. The app polls the project every second, so `edit_line` shows up in the teleprompter as soon as it's made.

## License

MIT
