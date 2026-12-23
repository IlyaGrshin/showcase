# How showcase works

What each part does, what was measured and why it is this way.

- **Driving: Xcode itself.** `showcase` talks MCP to `xcrun mcpbridge` and runs the whole take as one
  `DeviceInteractionSynthesize` chained command. Xcode's touch synthesis hits glass buttons and menus reliably
  (AXe's HID taps didn't). Xcode approves a client by the executable that runs the bridge, so it goes through a
  relay (`Bridge/main.swift`) compiled once into `~/Library/Application Support/showcase/showcase-bridge` and never
  rebuilt: rebuilding showcase, even changing its package, keeps the approval.
- **Elements:** a step's point can be an element's label (`"More"`) or identifier (`"#sparkles"`). Each Xcode
  call costs ~1.6 s, so elements can't be looked up during the take; a rehearsal plays the take step by step once,
  finds each element in the hierarchy Xcode captured after the steps before it, and caches the points
  (`targets-<hash>.json`, by steps, preparation, launch arguments, setup, device and the app's build: variants that
  only change the appearance share it, a new build rehearses again). A name matches a label, a field's placeholder or
  the text in it. The preparation's elements are found in the screen before it, every time. For a scene recorded in
  several languages, use identifiers.
- **Waiting and checking:** `waitFor` holds the take until an element is there (`"Loaded"`) or gone (`"!Loading"`); the
  still part is cut like any wait. `expect` says what must be on screen after a step and the waits behind it: all are
  checked in the rehearsal, the last action's after every take too (a failed one is recorded again).
- **Touches outside the app** (a permission alert, the Home screen) never reach its log. The rehearsal sees which
  elements belong to another app; such a touch opens an Xcode call of its own, its time is the call's start plus the lead
  measured on the take's logged touches (0.08–0.26 s), moved to the screen's first reaction near it. For a bare
  point, say `"system": true`. An app that doesn't start with the dylib runs without it, all its touches timed this way
  (typing, tilts and `slowdown` then aren't available).
- **Orientation:** `device.orientation` is set before the launch and put back at the end; all points are in the app's own
  orientation. A session takes them so only once it has seen the turned app, so a turned app gets a new one. System
  alerts are listed upright in a turned device and are converted; in `landscapeRight` Xcode leaves out those of their
  buttons that fall off the turned window: use `landscapeLeft`, or the point with `"system": true`. The device can't be
  turned during a take.
- **State:** `app.setup.state` `"restore"` starts every launch from the data the app had when showcase began, `"clean"` from
  none; both put the app's own data back at the end, on an error and on ^C (a killed run's copy is used by the next).
  App groups and the keychain, shared by the simulator's apps, aren't covered.
- **Devices:** an iPhone screen gets the picture in `assets/frames`; without one, and for other shapes (iPads, foldables), the
  frame is a plain drawn one, or
  `video.frame`. Camera framings fit the whole device into the canvas whichever side is longer.
- **Typing:** Xcode can type only as the last command of a call, which would split the take. A `type` step
  instead sends a touch at the screen's left edge (x = 1): the dylib keeps it from the app and the recording and
  types the step's text into the focused field itself, one character at a time (`cps`), with the caret hidden
  until the last character, so the keyboard shows no key presses.
- **Touches: logged in the app, drawn by the renderer.** `Touches/ShowcaseTouches.m`, injected with
  `DYLD_INSERT_LIBRARIES`, logs each touch phase with `CACurrentMediaTime` (the host's `CLOCK_UPTIME_RAW`) and
  flashes a 2 pt gray square at the screen's top-left pixel on every touch-down (hidden by the frame's rounded
  corner; the renderer aligns the log to the video by it). Xcode's own timings are approximate (a 0.06 s tap
  lands as 0.08–0.4 s, waits shrink); the log is the truth. The renderer then draws a touch
  designed in After Effects: a frosted-glass ring — the screen under
  it blurred (Gaussian Blur 100), a tint on top (16 → 24 → 36 %, then out) — whose outer and inner circles
  (diameters 53/88 → 160/104 pt) grow in ahead of the touch, press down to 99/64 pt at the touch and run out
  to 160 pt together after it, so the ring thins away. Presses, drags and swipes press down to a solid 28 pt dot
  that follows the finger, breathing 28 → 32 → 24 → 32, and are released the same way. A tap stays pressed as long
  as the finger is down and is released as it lifts (a context menu item needs ~0.3 s to show its highlight). Every segment is After
  Effects' zero-speed ease, cubic-bezier(out influence, 0, 1 − in influence, 1): mostly (0.33, 0, 0, 1). The
  project times them at 120 ticks a second (a tap is 1.17 s), played twice as fast by
  default (`touches.speed`). By default a spring follows the keys instead of the eases (`"curve": "spring"`,
  `damping` 0.82: from each key it heads for the next one's value with a response of 0.9 of the segment, so it
  lands on time but keeps its velocity across keys); `"curve": "ease"` plays the eases exactly. Since the ring
  leads into the touch, it can only be drawn afterwards, from the log;
  `"style": "app"` draws a plain disc live in the app instead.
- **Recording:** the simulator's framebuffer, read directly (`Sources/SimCapture`: CoreSimulator/SimulatorKit's
  `SimDisplayIOSurfaceRenderable` screen port, private), a frame on every change stamped with the host time, encoded
  by the hardware HEVC encoder at 80 Mbit/s. It holds the screen as the simulator composes it, Dynamic Island
  included, in Display P3, so colors are exact (a button's #0088FF came out #018AFF; through `simctl io
  recordVideo`, #078CE6). `"capture": "hevc"`/`"h264"` records with simctl instead, which is also the fallback.
  Under load the simulator's rendering itself jitters (a scroll's frames 2–50 ms apart at a steady 52 px each),
  so frame times still go through `dejitter`.
- **Slowed recording (`device.slowdown`):** the simulator renders heavy motion (a liquid glass morph, big blurs) at
  30–40 Hz on the Mac's GPU. With `"slowdown": 4` the app's time runs 4× slower while it's recorded
  (`Touches/ShowcaseTime.m`, injected next to the touch dylib): `CACurrentMediaTime` is interposed, display link and
  touch timestamps map onto the slow clock, waits are stretched (`dispatch_after`, dispatch timers, `Task.sleep`,
  `NSTimer`, `performSelector:afterDelay:`), network responses and web socket messages are held back (N − 1) times as
  long as they took (live data came in 4× sooner on the app's clock: a chart's fresh data landed in the middle
  of the chart's entrance), a scroll view's deceleration steps get the app's time (UIKit passes them its update
  cycle's host time: a flicked list jumped to its end in one frame), and every Core Animation animation is added with its speed divided by
  4 and its begin time moved onto the host's clock, since the render server runs on it (UIKit's delayed animations
  give theirs relative to the commit, `beginTimeMode` "relative": those delays are stretched instead; taken as
  absolute, they landed millions of seconds in the past and the bubbles' flights, the glass and fades with a delay
  jumped to their end; `SHOWCASE_TIME_DEBUG=1` in the app's environment logs every conversion). UIKit, SwiftUI, Core
  Animation and the app's own frame-driven code stay in step (measured: a 0.5 s sleep took 2.0 s and every kind of
  animation had moved 0.51 s of its way). The scene's timings are stretched for the take (sent to Xcode in parts of
  at most 30 s: it times a synthesize call out after about a minute), and the analysis divides the capture's and the
  touches' times by 4, so the video plays at the scene's speed with 4× the frames. The simulator's own Slow
  Animations (the `com.apple.UIKit.SimulatorSlowMotionAnimationState` notification, a fixed 10× drag coefficient)
  slows only UIKit's animations, not Core Animation's, display links or timers, so frame-driven parts would run
  ahead. Not slowed: wall-clock time (`Date`), `DispatchTime`/`ContinuousClock` readings and other processes
  (SpringBoard, the keyboard). A panel opening at 4×: 1 repeated frame in motion (7 without), 0 as
  the analysis starts (5).
- **Recording (simctl):** `simctl io recordVideo` at the display's cadence (120 Hz VFR). Xcode's bridge and session come
  up while the app launches, and a no-op command takes the session's slow first call (3–5 s right after a
  launch, and it lost its tap) during the settle time. Each Xcode call costs ~1.6 s for its screenshot and
  hierarchy, so the preparation is one chained call, checked in the touch log. A take whose touch count doesn't
  match the scene is kept as `<time>.failed` and recorded again (3 attempts).
- **Input stalls:** two events of one moving finger more than 80 ms and 10 pt apart mean the app got the touch
  late (a swipe in a sheet froze for exactly 1024 ms in some takes): the take is recorded again,
  like a stutter.
- **Freezes:** the screen standing still for 40 ms–0.5 s with motion right before and after (the changing frames
  within 30 ms of each other around the hole; a chain of holes counts as one; still where that motion is, so a
  Metal view animating elsewhere doesn't hide a freeze and a scrub's slight glide isn't one). In one sheet the
  list froze for ~200 ms after a swipe's release in some takes while the app's main thread sat idle in
  `mach_msg` (sampled): the hold-up is in the simulator's or Xcode's automation pipeline, not the app. Only
  stutters and freezes from `stutterThreshold` (80 ms) up are worth another take; shorter ones are reported.
- **Healing:** a step that stutters in two takes in a row gets 0.3 s more pause before it for the next take
  (reported, not written to the scene). Without recording the screen, 0 of 4 runs had late input; with it,
  about half the takes once froze — the capture's load matters, so captures are HEVC (the hardware encoder; 3
  of 3 clean against 2 of 3 with H.264), and a variant renders at background priority while the next records.
- **Smoothness:** a frame held over ~26 ms in the middle of motion (the frames around it came at the display's
  cadence) is a stutter: the simulator dropped frames or the app hitched (the chart's first render does, now and
  then). Such a take is kept as `<time>.stutter` and recorded again up to `stutterRetakes` times; with no clean
  take, the one with the least stutter is used. Frames repeated only because a slow motion stretched content
  the app drew at 60 Hz (a sheet's presentation) are reported, not retaken.
- **Frame times:** the simulator stamps captured frames unevenly (a scroll the app draws at a steady rate arrives
  2 ms, then 25 ms apart), and picking frames by those stamps made smooth motion judder. Within each run of
  motion, the frames that change where it moves most get their times from a local linear fit (±4 frames, at
  most 20 ms off), and the output shows the frame nearest each tick. Small changes between runs (a Metal view
  turning on its own while nothing else moves) keep their own times: glued to the last big change, a
  card's 3D stone froze for up to a second between steps. A slowed take (`device.slowdown`) keeps the stamps as they
  are: their jitter is already divided by the slowdown, and the fit glued a wave animation's frames (it stood still
  for its first ~5 output frames). Motion the app drew slower than the
  video's rate (a sheet's list scrolls at ~40 Hz in some takes) gets VideoToolbox in-between frames
  in final renders (`video.smooth`), only where it's large (more than 3/255 of the frame changes) and rigid
  (the next frame is this one shifted: a scroll) — of a sheet arriving or a menu closing over a morph, frame
  rate conversion made smears.
- **Analysis:** every captured frame's luma on a 96 px grid (cached as `capture.thumbs`). The touch log is
  aligned to the video by the first touch's indicator appearing at its point; the cut keeps `lead` before the
  first touch and `tail` after the last (moved within ±0.4 s to the frame closest to the opening one when that's
  clearly closer, `loopMatch`), and shortens any stretch where nothing moves to `maxIdle`. `speed` stretches
  play at another rate with eased ramps; at 0.5 every frame of the 120 Hz capture shows. Where the app drew at
  60 Hz (system sheets), a slowed frame held longer than one output frame gets an in-between one from
  VideoToolbox's frame rate conversion (`VTFrameProcessor`, ML, ~100 ms a frame; final renders only).
- **Render:** AVFoundation hardware decode → Core Image on Metal: background, soft shadow, the screen (Lanczos)
  inside the phone frame's opening (found automatically from the PNG's alpha), the frame on top (tinted by the
  background behind it: its hue and saturation at the metal's own luminance, mixed in by `frameTint`), the camera
  (framings and moves), the loop crossfade into the first frame. Each output frame shows the latest captured
  frame at its time: constant 60 fps without duplicating or blending. Background, shadow, frame and mask are
  rendered once per camera position; frames are pipelined three deep on the GPU; output is NV12 (BT.709).
  The contact sheet's tiles are taken from the frames as they're rendered. A draft renders at half size with a
  filtered affine scale instead of Lanczos, through the hardware encoder. Every output (`video.outputs`, e.g. a
  9:16 one with its own camera) is composed from the same decoded frames in the same pass.
- **Camera:** shots move with smootherstep, scaling geometrically. A `custom` shot with `"focus": "touch"`
  follows the finger (a critically damped spring toward the logged touch points, 0.45 s), kept so the screen
  still covers the canvas where it's larger than it.
- **Encoding:** `x264` by default: libx264, Main profile,
  preset `fast`, constant quality RF 22, MP4 with faststart, constant 60 fps, level 5.1 (1920×1920 at 60 fps exceeds
  level 4.0). `--encoder videotoolbox` uses the hardware H.264 encoder, which at 1920² is no faster than x264.

Speed on an M4 for a 25 s demo: `make` 46 s = recording 34 s (the scene's 26.5 s plus ~7 s to
launch, connect and prepare) + analysis 2 s + render 9.3 s; `render` 9.3 s, `render --draft` 3.8 s. Measured
and left alone: x264 `fast` alone takes ~7 s and already uses every core (two halves in parallel: 6.7 s), the
pipe into ffmpeg costs ~0.4 s; a HEVC capture (`device.capture`) has the same quality as H.264 (38.5 vs
38.6 dB against a lossless screenshot) in 40% less space; the hardware encoder bounds a draft (~1.5 s).

## Debugging

- `SHOWCASE_DEBUG_COMMANDS=1` prints each Xcode command and the touches the app logged for it
- `SHOWCASE_NO_LIBRARY=1` runs the app without the touch dylib
- `SHOWCASE_NULL_ENCODER=1` renders without encoding (composition timing)
- `background <name> <out.png>`
- `probe <touches.jsonl> "<command>" [n]` times Xcode calls against the touches the app logged
- `SHOWCASE_PREVIEW_SNAPSHOT=<png>` makes `preview` save the frame shown after two seconds and quit
- `SHOWCASE_DEBUG_TIMES=a,b` makes `check` print raw and dejittered frame times between a and b
- `SHOWCASE_DEBUG_SMOOTH=1` logs every in-between frame the render makes
