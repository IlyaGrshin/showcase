---
name: showcase
description: Make an app demo video from a scenario in one go with the local showcase tool — read the scenario, open the app in the iOS Simulator, find the elements, write the scene, record, check and send a 1920×1920 60 fps MP4 (glass touches, camera moves, seamless loop). Use for "/showcase <scenario>", "record a demo/video of …", re-rendering or reviewing a showcase video.
argument-hint: "<scenario: start screen, then what the finger does, in order>"
---

# showcase

One command: the user gives a scenario ("Starts on Home. Open the menu, pick Large. Tap the card, scrub the chart.
Scroll the sheet. Close. Loop."), you deliver the finished MP4. Don't ask for approvals or a
storyboard; ask only if the scenario can't be mapped to a screen of the app at all. Make sensible choices
(framing, waits, camera) yourself and mention them in one line when you send the video.

The tool is the `showcase` command. Its folder, `<showcase>` below, is `realpath ~/.claude/skills/showcase/..`
(docs/scene.md there has the full scene format). If the command isn't found, run `<showcase>/.build/release/showcase`;
if that's missing or older than the sources, run `zsh <showcase>/install.sh`, which also says what else is needed.
`scenes/…` below is `<showcase>/scenes/…`.

## Steps

1. **Preflight.** Xcode must be running (`pgrep -x Xcode`; else `open -a Xcode` and wait). A simulator must be
   booted (`xcrun simctl list devices booted`); prefer the one the app's project uses. If a call fails with
   "isn't approved", run `showcase approve <the project>` and ask the user to allow it from the Xcode MCP
   menu bar icon — the only thing the user may need to do.

2. **The app.** It's the current project's app unless the scenario names another. Read the project's
   CLAUDE.md for the bundle id, how to build and install for the simulator, and launch arguments that open a
   screen directly (e.g. `-screen home`). Build and install the current code.

3. **Draft the scene** as `<showcase>/scenes/<short-name>.json`: app bundle id and launch
   arguments for the start screen, and one step per action of the scenario with an `id`. The look and pace come from the
   scene's `"style"` (`styles/house.json` unless it says otherwise): leave out what the style already sets, and put a
   taste that should hold for more videos into a style, not into each scene. Timing that works:
   - Taps are plain (`"tap": …`, no hold). Waits after a tap: 0.8 s before tapping into a menu it opened,
     1.0 s after a layout change, 1.3 s after a sheet or screen opens (its content needs to settle), ~0.4 s
     between gestures on the same screen.
   - Scrubs and drags: `"drag": { "from", "to", "hold": 0.15, "duration": 1.0, "rest": 0.15 }`.
   - Scrolls: `"swipe"` with `"duration": 0.45–0.5`; leave 0.6 s between two scrolls.
   - Text: tap the field, wait 0.6, then `{ "type": "…", "cps": 8 }`.
   - Start with `{ "wait": 0.3 }`; end with a wait of ~1.4 s after the last action.
   - Camera: `top` when the action is in the screen's upper half, `bottom` for the lower half (keyboard,
     composer), `full` while scrolling a list or when the action spans the screen; move between them on step
     anchors (`"at": "<id>"`, `"offset": -0.1`, `"move": 0.6`) and come back to the opening framing after the
     last action (`"at": "<last id>.end", "offset": 0.6`) so the loop is seamless.
   - Loading: `{ "waitFor": "!Loading" }` or `{ "waitFor": "Results" }` instead of a long guessed wait.
   - `"expect": "Name"` on the steps that matter (what must be on screen after it, `"!Name"` for gone): a broken scene
     then fails in the rehearsal with the screen's labels, not in the finished video.
   - The app's state: `app.setup` with `"state": "clean"` for first-launch stories, `"restore"` when the scene changes
     the app's data (every take then starts alike), `permissions` to keep alerts away, `openURL` for a deep link.
     System alerts that belong to the story are tapped by label like anything else.
   - Landscape: `"device": { "orientation": "landscapeLeft" }`; points stay the app's own.
   - Preparation (`app.prepare`): open and close a menu or sheet once if its first appearance is slow.

4. **Find the points** from the real UI, not from screenshots — in one call:
   - Write the steps with the labels you expect (`"tap": "Expanded"`; matching ignores case and takes a part of
     a label) and `[x, y]` guesses for what has no element, then `showcase explore scenes/<name>.json`: it plays
     the scene step by step on a fresh launch and lists the screen's elements (type, label, #identifier,
     point) after each step; a missing element is reported with the similar labels on screen, and skipped.
     Fix the scene from that map; one more `explore` if you changed a lot.
   - For a single screen: `showcase look --summary` (elements only), `showcase look --do '<step JSON or
     command>' --find "Label"` (one action, then the points you need). `showcase launch` relaunches as a take.
   - Use `[x, y]` for what has no element (a `$TICKER` inside text, a chart, a list area to scroll): take it from
     the frames in `look` without `--summary`.

5. **Make it:** `showcase make scenes/<name>.json` (~30–90 s). It retakes on lost touches, stutters, freezes
   and late input (from 80 ms), keeping the best take.

6. **Check it yourself** (don't send these to the user):
   - Read `scenes/<name>/<name>.sheet.png` (a frame every 0.5 s): every step happened, in order; nothing
     important is cut or covered; the camera frames the action; the end matches the start.
   - Read `scenes/<name>/<name>.json`: `touches` (each step's times), `stutters` (any left), `camera`.
   - Fix and repeat: wrong point or missed step → fix the scene, `make` again; too slow or rushed, camera,
     background, touch style → change the scene and `showcase render scenes/<name>.json` (~8 s, same take).
     `showcase check` prints the plan without rendering. Two or three rounds at most.

7. **Send** `scenes/<name>/<name>.mp4` with SendUserFile (without that tool, give its full path) and one line: what's in it, the choices you made
   (framing, length), and anything you couldn't do.

## Knowing the tool

- Xcode's waits are approximate (a 0.06 s tap lands as 0.08–0.4 s, waits can shrink); the touch log decides
  the real timings. Context menu items highlight only after ~0.19 s of press, so a plain tap shows no
  highlight — the user prefers the quick tap anyway.
- Touches are drawn by the renderer (a glass ring designed in After Effects): restyle with
  `touches.color` (the style's by default; white over dark screens), `scale`, `opacity`, `speed`, `curve`
  — a re-render, no new take.
- More formats from the same take: `video.outputs` (e.g. `{ "name": "story", "size": [1080, 1920],
  "camera": [{ "framing": "full" }] }`); light/dark or languages: `variants` (use `#identifiers` across
  languages).
- Captures read the simulator's framebuffer (exact colors, Dynamic Island included); `make` lengthens the
  pause before a step that stutters in two takes in a row and says so — copy that into the scene.
- Heavy animations that stutter in every take: `device.slowdown: 4` records the app 4× slower and plays it at speed.
- A phone that turns: `tilt` steps with `video.model` (3D, upright iPhones only).
- "the scene ends on another screen than it starts on": the loop's crossfade will show; add the last step that
  returns, or set `loopCrossfade` to 0.
- Failed takes pile up: `showcase clean scenes/<name>.json`.
- Looks: Display P3 by default (`video.color: "srgb"` for players that ignore color tags), `video.motionBlur: 30` (blur on
  flicked lists), `touches.preset: "renders"` (a softer tap); zoom-ins past 1.5×
  are sharpened by super resolution on their own.
- Slow motion: `video.speed` (`{ "at": "<id>", "duration": 0.8, "rate": 0.5 }`); motion the app draws below
  60 Hz is smoothed with VideoToolbox in final renders (only rigid shifts like scrolls).
- The simulator sometimes delivers a gesture a second late or freezes a list for ~200 ms; that's outside the
  app (its main thread sits idle) and `make` retakes it. If every take freezes at the same step, give that
  step more room before it.
- `showcase preview scenes/<name>.json` opens a live window (recomposed on every save) — suggest it when the
  user wants to tune the camera or timing themselves.
- Output: x264 Main, RF 22, preset fast, level 5.1, Display P3 (sRGB curve, BT.709 matrix), CFR 60.
