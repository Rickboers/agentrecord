---
name: agentrecord
description: Record your Mac's screen or take a screenshot from the command line without getting in your way (full display, one window or chosen apps), at full screen resolution with a big smooth pointer and click rings, saved to Downloads with a short name that says what it shows. Use whenever a task needs a screen recording or a real-screen screenshot on the Mac (demos, how-to videos, bug reports, recording an app or web page).
---

# agentrecord: screen recordings and screenshots on your Mac

`agentrecord` is a command-line screen recorder for macOS 14+ (https://github.com/Rickboers/agentrecord).
It records in the background with the hardware encoder: no window, no focus change. A menu bar item
shows a red dot and the time while anything records.

## Recipe: video

1. `agentrecord doctor`: if Screen Recording isn't allowed, tell the user which app to allow and stop.
2. `agentrecord list`: find the display, app name or window id you need.
3. Start with a `--name`, do the thing, stop:
   ```sh
   agentrecord start --window-of "Safari" --title "Pricing" --name "pricing page walkthrough"
   # ... drive the page or app ...
   agentrecord stop          # waits for the file, prints JSON: output, seconds, size, fileMB, renderSeconds
   ```
   Or a fixed length: `agentrecord start --name "..." --duration 30 && agentrecord wait`.
4. Check the JSON: `state` must be `done`, `output` is the file. If `renderError` is set, the file is the
   plain recording without the big pointer; say so. Look at a frame
   (`ffmpeg -ss 2 -i <output> -frames:v 1 f.png`) before using it.

## Recipe: screenshot

```sh
agentrecord shot --name "settings page empty state"           # main display -> ~/Downloads/settings-page-empty-state-dec5-1502.png
agentrecord shot --window-of "Safari" --name "..." --copy      # one window, also on the clipboard
```
Prints JSON `{output, size, fileKB, copied}`. Same targets as recordings; native resolution by default
(`-q 1080p` to shrink), `--format jpg` for a smaller file. Only use `--copy` when the user asked for it:
it replaces what's on their clipboard.

## Names (required)

- ALWAYS pass `--name` with 2 to 5 words saying what is captured: `--name "onboarding flow demo"`.
  The file becomes `~/Downloads/onboarding-flow-demo-dec5-0750.mp4` (slug + month/day + time; `-2`, `-3`
  if taken), so the user finds it by name.
- Don't put dates, "recording" or "screen" in the name; agentrecord adds the time itself.
- Put it in a project folder with `-o "<folder>/"` (trailing slash = that folder, same automatic name) or
  an exact `-o ".../name.mp4"` that doesn't exist yet.

## Targets

| Want | Flags |
| --- | --- |
| Main display | (none) or `--display 2` |
| One window, even if covered | `--window <id>` or `--window-of "App" [--title "text"]` |
| Only some apps, rest black | `--app Safari --app Figma` |
| Everything except an app | `--exclude-app Messages` |
| Part of the screen | `--rect X,Y,W,H` (points) |

A window on another Space or minimized can't be captured; the error says so.

## Pointer and clicks

- Default `--cursor big`: the real pointer is left out while recording and a large, smoothly gliding copy
  (same shape: arrow, hand, text cursor) is drawn in when the recording stops, with a ring on each click.
  It hides after 2 s without movement. Drawing takes about a seventh of the clip's length.
- `--cursor normal` for the plain macOS pointer, `--cursor off` (or `--no-cursor`) for none,
  `--no-clicks` for no rings.

## Settings and quality

- `agentrecord settings` shows the defaults (folder ~/Downloads, native resolution, 30 fps, H.264, big pointer,
  clicks on...). Native resolution is the default: keep it, edits scale down later. Don't change settings unless the user asks; use flags for one recording instead.
- `-q native|4k|1440p|1080p|720p` (native is the default, never upscales), `--fps 60` for smooth scrolling, `--codec hevc` for
  smaller files, `--size 1920x1080` for an exact frame.
- `--audio` for system sound, `--mic` for the microphone (separate track, macOS 15+).

## Recent files

`agentrecord recent [N] [--json]` lists the newest recordings and screenshots. The menu bar item shows
the same list; a click there opens the file in Quick Look, and hovering shows a preview with Copy file,
Copy path, Open, Show in Finder and Move to Trash.

## Rules

- One recording per take; stop it before starting the next unless you mean to run two.
- Don't move the user's mouse or bring windows to the front to record them: `--window` records covered windows.
- If `start` fails, read the `error` and the `log` file it names; don't retry blindly.
- Memory is ~50-150 MB while recording; disk is about 25 to 150 MB/min at native 30 fps, depending on how much moves.
