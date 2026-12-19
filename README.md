# Booth

A macOS app for voicing videos. A project is any video plus the lines you read over it, each with a start and a finish. Booth shows a teleprompter in time with the video, records full passes, single lines, or just a few words, then cleans up the audio and muxes it back onto the video.

Booth is one of four modes that share one project timeline: **Booth** (voice), **Stage** (record the screen), **Cutting Room** (edit) and **Board** (motion graphics made in Booth). The project list stays in the sidebar in every mode, by each project's short name (right-click → Rename… changes it). See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

It also runs as an MCP server, so Claude (or another MCP client) can make projects, edit lines, check whether each line fits its slot and tighten the ones that run long while you read.

## Making a project

**New Project… (⌘N)**: pick any video, then choose where the lines come from:

- **Start empty**: play the video and add lines as you go.
- **Paste text**: each paragraph (or sentence) becomes a line, spread over the video by length.
- **Import a file**: `.srt` and `.vtt` subtitles and Booth `.md` scripts keep their times; `.txt` is spread like pasted text.
- **Draft from the video's speech**: whisper transcribes the video's own audio and starts a new line at each pause, which is handy for re-voicing a narrated video.

Then shape the lines in the editor under the list:

- **Add** (⇧⌘N), **Split** (⇧⌘K), **Merge** (⇧⌘J) and **Delete** lines.
- Set the selected line's **Start** and **Finish** from the playhead (⌘[ and ⌘]), or type the times and nudge them by a tenth of a second in the inspector.

Lines stay in time order and never overlap. ⌘Z undoes line and take edits. **Export lines…** writes `.md`, `.srt`, `.vtt` or `.txt`. Exporting an `.md` links it to the project, and from then on **Save to .md** keeps the two in sync.

## Booth scripts (.md)

A folder of scripts (by default `~/exp/video-artifacts/scripts` when it exists, else `~/Music/Booth/Scripts`; set `BOOTH_SCRIPTS_DIR` or use the folder button) shows in the sidebar under the projects. Click one to make a project from it, or use **Import Script… (⌘O)**. A script is a Markdown file with a link to the video and a table of timed lines:

```markdown
- **Record over:** [`ep1.mp4`](../videos/ep1.mp4), the silent cut.
- **Reference read:** [`ep1-vo.mp4`](../videos/ep1-vo.mp4), optional: a guide read used to estimate pace.

| # | Start | Finish by | On screen | Read |
|---|---|---|---|---|
| 1 | 0:00.5 | 0:04.4 | Title | It follows orders. The question is whose. |
| 2 | 0:05.0 | 0:11.8 | Know  | Four controls you already answer for. |
```

Columns are found by header, so order and extra columns don't matter; `#` and `Read` are required.

## How it works

- **Projects** live in `~/Music/Booth/Projects/<id>/project.json`: the timeline (video, takes, lines), word timings, measured pace. A linked `.md` is only rewritten when you ask (`save_script`).
- **Punch-ins are non-destructive.** Each recording is a pass (full, line, or words) covering a range of video time. Passes are laid down in order with 15 ms crossfades; toggle or delete them in the Takes list.
- **Word redubs** align the script to whisper's word timings and cut halfway into the silences either side, so a fix of two or three words drops in cleanly.
- **Sync** starts the player at a host time 0.3 s ahead and places each take from the host time of its first sample.
- **Fit** estimates each line's read time from the reference read for that line, scaled by syllables changed and by your measured pace.
- **Processing chain:** optional DeepFilterNet enhancer, high-pass, denoise, gate, EQ, de-ess, compression, loudness normalisation (LUFS), and a lookahead limiter. Presets: SM57, Podcast, Broadcast, Clean only, Raw.

## Background music

Every mode's finishing panel has a **Music** section with three sources:

- **Make**: Booth writes the music itself, so it's free to use anywhere. Pick a mood (calm, hopeful, focused tech, warm acoustic, minimal pulse), a tempo and an energy; **Another** rolls a new variation. The bed is exactly as long as the project and ends on the home chord.
- **Library**: audio in `~/Music/Booth/Library` and any folders you add, with length, an estimated tempo and loudness.
- **Search**: free tracks from [Openverse](https://openverse.org). By default only CC0 and public-domain tracks; turn on **Include CC BY** to also get tracks that need a credit. Downloads keep a `.license.json` beside them, the credit is stored with the project, and every export gets a `<name>.credits.txt` beside it. NC, ND and SA licences are never offered.

How the generator works: a chord progression for the mood (one is picked per seed), voiced for smooth movement between chords, played by a few soft layers rendered offline at 48 kHz: a pad of detuned, band-limited saws through a low-pass that opens with the energy and a slow chorus; an electric piano or bell (two-operator FM) or a plucked string (Karplus–Strong); a sine bass; an arpeggio with a ping-pong echo; light kick and shaker for the moods that have them; a stereo reverb. Each layer fades in above its own energy threshold, and the energy follows a curve: a sparse intro, a swell into each section (taken from gaps between script lines), slightly less under speech, and a thinner ending. The master is set to −16 LUFS with true peaks under −1 dBTP. The same settings always give the same samples, and the file is cached in the project's `music/` folder.

How it sits under the voice: **Balance against the voice** (on by default) measures the voice's loudness while it speaks and sets the music a fixed number of LU under it (−20 by default), so music sits the same way in every project however loud the take is. The music also gets a gentle dip around 3 kHz where speech is clearest, ducks under the voice (8 dB by default), and fades in and out. **Check the Mix** reports the voice, the bed, the music under speech and in the gaps, the margin between voice and music in the speech band (a warning under 12 dB), and true peak; **Listen** plays 15 s of the finished mix from the playhead. Exports are stereo: the voice in the centre, the music with its width.

From the command line: `Booth music generate|analyze|search|get|library|add|mix|report|preview|credits|remove` (run `Booth music` for the arguments), and `Booth music-test <out-dir> [projects-dir] [project]` checks all of it.

## Board: motion graphics

A Board project's picture is a **motion document**, a `.boothmotion` folder (`scene.json`, its own HTML player, sprites; format in [docs/MOTION.md](docs/MOTION.md)). Booth plays it in a web view, renders it frame by frame (any frame always looks the same), and treats the render as the project's video, so it's voiced, edited and exported like any other.

- **Start** from a go-draw diagram (auto-directed into camera shots against your lines), from a `.boothmotion`, or **attach** one to an existing project: the project keeps its own video, lines and takes, and Board exports the motion under its voice.
- **Edit** in the preview: click to select, drag to move, the inspector for props, presets and keyframes at the playhead, camera shots, beats from the lines, undo. Edits made over MCP show up live.
- **Sprites from go-draw** (the diagram tool at draw.biswas.me): **Add → Sprite from go-draw**, **New Sprite in go-draw…** (opens a blank drawing), and **Import/Refresh from go-draw** (brings in new drawings and re-exports sprites whose drawing changed; each sprite remembers its drawing and revision). The go-draw token lives in `~/Library/Application Support/Booth/godraw.json` (mode 0600), never in the repo.
- **manim-style motion**, built into the player (no Python): **code** (highlighted, written token by token, a focus box that glides between lines while the rest dims, and a morph to the next version where kept tokens glide, removed ones fade and added ones grow), **math** (TeX via KaTeX, written on, and morphs where matching symbols move), **axes and graphs** (drawn on, a dot tracing the curve, the curve bending into the next function), path shape morphs, and the presets Write, Create, FadeIn, Transform, Indicate and Circumscribe. **Add → Code / Math / Axes and Graph**; select one and **Morph at Playhead** for its next state.

From the command line: `Booth board list|outline|create|new|open|attach|redirect|render|export` and `Booth motion-frame|motion-render|motion-sheet|motion-outline|motion-edit <bundle> …`.

## Install (beta)

**0.1.0 is the first beta.** It runs on **macOS 15 or later on Apple silicon (M1 and newer)** only; Intel Macs aren't supported yet.

1. Download the latest Apple silicon DMG from [Releases](https://github.com/anchoo2kewl/booth/releases), open it and drag **Booth** to **Applications**.
2. The app isn't notarized yet, so the first time, right-click Booth → **Open** → **Open** (or System Settings → Privacy & Security → **Open Anyway**).
3. For transcription, fit checks and the enhancer, install the helpers ([Homebrew](https://brew.sh) needed): `scripts/install-models.sh` from this repo (whisper-cli, the `base.en` model, deep-filter).

Booth asks for the microphone when you first record, and Stage asks for screen recording and the camera.

## Updates

Install the first update-capable build from the DMG. Booth checks GitHub for a stable release at launch and every hour.
Click **Install Booth** in the toolbar when an update appears. Choose **Restart to Update** when your work is complete.
The Booth menu also has **Check for Updates…** and **Automatically Install Updates**. Automatic installation is off by default. Booth applies the downloaded update when it quits.

GitHub Actions builds and tests the Apple silicon DMG and ZIP on main and pull requests.
Push a higher stable version tag such as `v0.1.1` to publish both files in one release.
GitHub signs build provenance for both downloads. Verify a download with `gh attestation verify FILE --repo anchoo2kewl/booth`.
The updater checks the ZIP against the SHA-256 digest from GitHub. It checks the app identifier, version and code signature for integrity. It trusts the GitHub release account for publisher identity.
These builds do not have Apple notarization.

## Build

Requires macOS 15 on Apple silicon and the Command Line Tools.

```sh
scripts/build.sh release        # .build/release/Booth
scripts/bundle.sh               # ad-hoc signed ~/Applications/Booth.app
scripts/install-models.sh       # whisper-cli, the base.en model, deep-filter
scripts/make-dmg.sh 0.1.0       # .build/Booth-0.1.0-arm64.dmg (ad-hoc signed, arm64)
```

`build.sh` calls `swiftc` directly, because SwiftPM's manifest linking is broken on Command Line Tools 27. `Package.swift` works where SwiftPM is healthy.

## MCP

```sh
claude mcp add booth -s user -- ~/Applications/Booth.app/Contents/MacOS/Booth mcp
```

The MCP server is built so an agent can record, understand, edit and finish a long session without spending many tokens: replies are short text (capped near 6 KB, with a `cursor` to page on) or one small JPEG, a session is understood from a cached analysis instead of watched, and many edits go in one call.

| Tool | What it does |
|---|---|
| `list_projects`, `create_project`, `project` | Projects (from a video, a Stage recording or a `.md` script), and one project in brief. |
| `overview` | What happens when: segments by window or scene, clicks, typing, shortcuts, on-screen text (OCR), speech, a transcript excerpt. Cached in the project's `.mcp/`. |
| `look` | One contact-sheet JPEG over a range (or exact times), or one frame with an optional crop, through the finished look or the raw source. |
| `transcript`, `search` | What's said, by sentence (`make: true` transcribes), and finding text across speech, screen text, window titles and lines. |
| `draft_script`, `lines`, `check_fit` | Voice-over beats with time windows and syllable budgets; lines (get, set all in one call, add, split, merge, retime, edit); only the lines that don't fit. |
| `edit`, `undo` | Many ops in one all-or-nothing step: cuts, cut by transcript text, fillers, pauses, speed, freeze, zooms, layouts, annotations, transitions, captions, music, leveler, fades, loudness, look. Every call is undoable (history on disk). |
| `render_preview`, `export`, `job`, `send_to_booth` | A quick low-res preview with a contact sheet; full exports and hand-offs to Booth as background jobs. |
| `music`, `find_music` | Background music: free search (Openverse, CC0/PD; CC BY with credit), the library, beds made in Booth fitted to the project, balance against the voice (LU under it), ducking, voice-band dip, a mix report (masking, levels) and a short listen. `find_music` lists audio files in `~/Music` and the project. The `edit` op `music{file \| generate{…}, bed_db, volume_db, …}` sets music as part of a bigger edit. |
| `motion` | A project's motion document: a short outline; batched ops (props, add/remove elements, presets, keyframes, morphs, camera shots, beats, sprites from go-draw drawings or made from a compact element spec), each call one `undo` step; refresh changed go-draw sprites; attach, open or make one from a diagram; render the picture. `look` shows a Board project's scene live. |
| `voice`, `script_file` | Booth takes (transcribe, analyze, process) and line files (save to `.md`, export `.srt`/`.vtt`/`.txt`, list scripts). |
| `app` | Drives the running app over a local socket: status, open a project, switch mode, play, pause, seek, pick a line, open the teleprompter, start/pause/mark/stop recordings. |

The old tool names (`edit_line`, `get_project`, `process_and_export`, …) still work. The app polls project.json every second, so changes made over MCP show up straight away.

## Checking changes

`Booth selftest <project> <out-dir>` checks the shared core end to end (take mix, params, project round trip, undo, a compositor export). Set `BOOTH_PROJECTS_DIR` to run it, or `Booth mcp`, against a copy of your projects.

## License

MIT (see [LICENSE](LICENSE)). The motion player bundles [GSAP](https://gsap.com) (GreenSock's no-charge [standard license](https://gsap.com/standard-license)), [KaTeX](https://katex.org) (MIT, `Resources/motion-player/vendor/KATEX-LICENSE`) and [Prism](https://prismjs.com) (MIT).
