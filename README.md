# agentrecord

Get clean screen recordings and screenshots of your Mac without stopping what you're doing. You (or
your AI agent) run one command to start, one to stop, and a sharp, full-resolution video lands in your
Downloads with a name that says what's in it: `onboarding-flow-demo-dec5-1502.mp4`. Nothing pops up,
nothing steals focus, and the pointer comes out big and smooth, with a ring on every click.

- **Find it later:** files are named after what they show, straight in Downloads (or any folder you pick).
- **Record just what matters:** the full screen, one window (even when it's covered), or only the apps you choose.
- **Looks edited already:** a large pointer that glides instead of jitters, changes shape like the real one,
  shrinks and rings when you click, and fades out when you stop moving.
- **Screenshots too:** same targets, same names, one flag to put the image on your clipboard.
- **Always one click away:** a small menu bar item to record, take a screenshot, look at any of your last
  8 files in Quick Look, and copy them straight into Slack, Messages or Finder.
- **Sharp text:** every screen pixel by default (3456x2234 on a 16" MacBook Pro), at a constant high quality.
- **Light:** hardware encoder, about 5% CPU and 50 to 150 MB of memory while recording, ~20 MB for the menu bar item.
- **Safe with long takes:** if anything crashes, the file stays playable up to its last few seconds.

## Install

```sh
git clone https://github.com/Rickboers/agentrecord.git
cd agentrecord
./install.sh            # builds AgentRecord.app into ~/Applications, links `agentrecord`, starts the menu bar item
agentrecord doctor      # checks Screen Recording permission and tells you which app needs it
```

Needs macOS 14 or newer (15+ for `--mic` and Screen Recording of mouse clicks with the normal pointer) and
Swift (the Xcode Command Line Tools: `xcode-select --install`).

**Permission.** macOS asks for Screen Recording once per app:
- Commands you run in a terminal use the terminal's permission (Terminal, iTerm, your editor, Claude...).
- The menu bar item's Record and Screenshot buttons use AgentRecord's own permission. Open the menu and
  pick **Allow Screen Recording…**, then turn on AgentRecord in System Settings > Privacy & Security >
  Screen & System Audio Recording.

If you have an Apple Development certificate, `install.sh` signs with it so the permission survives
rebuilds; without one the app is signed ad hoc and macOS asks again after each rebuild.

## Record

```sh
agentrecord list                                   # displays, apps with windows, window ids
agentrecord start --name "onboarding flow demo"    # main display -> ~/Downloads/onboarding-flow-demo-dec5-1502.mp4
agentrecord stop                                   # stops, draws in the pointer, prints the file and stats as JSON
agentrecord start --window-of Safari --title "Pricing" --name "pricing walkthrough"   # one window, even when covered
agentrecord start --app Safari --app Figma         # only those apps' windows, the rest black
agentrecord start --duration 20 --name "quick clip" && agentrecord wait   # 20 s, block until the file is ready
agentrecord status                                 # what is recording right now
agentrecord record --name "..."                    # the same in the foreground, until Ctrl-C
```

`start` returns as soon as the first frame is captured and prints JSON with the `id` and `output` path.
`stop` waits until the file is finished and prints its length, size, frame counts, peak memory and how long
drawing the pointer took (`renderSeconds`, usually about a seventh of the clip's length).

## Screenshot

```sh
agentrecord shot --name "settings page"            # main display -> ~/Downloads/settings-page-dec5-1502.png
agentrecord shot --window-of Safari --copy         # one window, also on your clipboard
agentrecord shot --rect 0,0,800,600 --format jpg   # part of the screen, as JPEG
```

Screenshots are native resolution (Retina) by default and paste at their real size, like macOS's own.

## Recent files

```sh
agentrecord recent           # your newest recordings and screenshots
agentrecord recent 20 --json
```

## The menu bar item

A small record icon that turns into a red dot with the running time whenever anything records (from the
menu or from any terminal). Its menu has:

- **Record screen / Stop recording** and **Take screenshot**
- **Recent:** your last 8 recordings and screenshots with a thumbnail, length or size and age. Click one to
  see it in Quick Look (videos play, screenshots show full size; ← → flip through the others, Esc closes).
  Hover one for a big preview and Copy file (paste it into Finder, Slack, Messages, WhatsApp), Copy path,
  Open in Preview or QuickTime, Show in Finder and Move to Trash.
- **Settings** with checkmarks: quality, frame rate, codec, system sound, microphone, pointer style,
  clicks, and the folder recordings go to.

It starts at login. `agentrecord menubar --uninstall` removes it, `agentrecord menubar --install` brings it back.
`agentrecord menubar --preview-latest` checks that Quick Look works: it shows your newest file for a moment
without taking focus, then prints what happened.
You see the icon, but your recordings and screenshots don't: agentrecord paints over its spot. macOS also
shows its own purple screen-recording indicator, which no app can hide.

## The pointer

| `--cursor` | What you get |
| --- | --- |
| `big` (default) | 2x pointer drawn in after recording: glides smoothly, keeps the real shape (arrow, hand, text), shrinks and rings on clicks, hides after 2 s without movement |
| `normal` | the plain macOS pointer (`--clicks` adds macOS's click circles on 15+) |
| `off` | no pointer (`--no-cursor` works too) |

`--no-clicks` leaves out the rings. If drawing the pointer ever fails, you still get the plain recording and the
JSON says why (`renderError`).

## File names

`--name "what this is about"` gives `<name>-<month><day>-<HHmm>.mp4`, e.g. `pricing-walkthrough-dec5-1502.mp4`
(lowercase, words joined with `-`, at most 40 characters). Without `--name` the name comes from what you record:
a window gives the app plus the start of its title (`safari-pricing-dec5-1502.mp4`), `--app` gives the app names,
the full screen gives `screen` plus the app in front, and `--rect` adds `area`. A name that is taken gets `-2`, `-3`.
`-o file.mp4` picks the exact file (and fails if it exists); `-o some/folder/` keeps the automatic name in that folder.

## Settings

```sh
agentrecord settings                  # every setting, its value and what it does
agentrecord settings quality 720p     # change one
agentrecord settings folder ~/Movies/clips
agentrecord settings reset            # back to defaults (or: reset fps)
```

| Setting | Default | What it does |
| --- | --- | --- |
| folder | ~/Downloads | where recordings and screenshots are saved |
| quality | native | native (every screen pixel), 4k, 1440p, 1080p or 720p (never upscales) |
| fps | 30 | 1 to 120, 60 for smooth scrolling |
| codec | h264 | h264 plays everywhere, hevc makes smaller files |
| cursor | big | big, normal or off |
| clicks | on | rings on mouse clicks |
| audio | off | system sound |
| mic | off | microphone as a second track (macOS 15+) |
| menubar | on | the red dot while recording |

Flags win for one recording (`--fps 60`, `--cursor normal`, `--audio`...).

## Quality

By default you get every pixel of your screen (native), so small text stays readable when you zoom in later.
The encoder keeps a constant high quality instead of a fixed bitrate: a still screen costs a few Mbps, busy
scrolling more, and text never smears. A smaller preset sets the short side of the video (1080p = 1080 px) and
never upscales: a 16:10 MacBook screen at 1080p comes out 1670x1080. Use `--size 1920x1080` for an exact frame
(the screen is fitted inside with black bars), or `--bitrate MBPS` for a fixed bitrate. Screens wider than
4096 px (5K, 6K) are recorded in HEVC, since H.264 hardware stops there; the JSON says so in `note`.

When nothing on screen changes, macOS sends no new frames; agentrecord repeats the last one so the file keeps
a constant frame rate and edits cleanly. If the Mac sleeps mid-recording, the file gets a jump instead of
minutes of copies.

## For AI agents

`skill/SKILL.md` is a ready-made skill (Claude Code, Codex and other agents that read SKILL.md files): copy the
`skill` folder into your agent's skills folder as `agentrecord`. Everything prints JSON, nothing needs a click.

## Files

Recording state lives in `~/Library/Application Support/agentrecord/` (one JSON and one log per recording in
`sessions/`, cleaned after a week; `shots.json`; `settings.json`). The menu bar item's login entry is
`~/Library/LaunchAgents/app.rickai.agentrecord.plist`.

## Code

`Sources/agentrecord/`: `main.swift` (commands, background start, stop, pointer render step), `Recorder.swift`
(ScreenCaptureKit to AVAssetWriter, constant frame rate), `Cursor.swift` (pointer tracking and the Core Image
render), `Shot.swift` (screenshots), `AlwaysOn.swift` (menu bar item and login item), `MenuBar.swift` (the dot
when the menu bar item isn't running), `Target.swift` (displays, apps, windows, output size), `Sessions.swift`
(state files), `Options.swift` (flags), `Settings.swift` (settings and file names). No dependencies.

## License

MIT, see [LICENSE](LICENSE).
