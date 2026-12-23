# Scene format

```jsonc
{
  "name": "demo",
  "style": "house",                                      // look and pace under the scene's own: styles/<name>.json ("house", "neutral") or a path
  "device": { "simulator": "iPhone 18 Pro" },          // UDID or name; booted one if omitted; "statusBar": [...simctl args] (default 9:41, full battery not charging, full bars);
                                                         // "capture": "framebuffer" (default) | "hevc" | "h264"
                                                         // "slowdown": 4 — the app's time 4× slower while recorded, played back 4× faster (1: off)
                                                         // "orientation": "landscapeLeft" | "landscapeRight" | "portrait" | "portraitUpsideDown"
                                                         // "iphone": UDID + "runner": .xctestrun — a physical iPhone over USB instead (see Device.swift)
  "variants": [                                          // optional: each recorded and rendered as <name>-<variant>
    { "name": "light", "appearance": "light" },
    { "name": "dark", "appearance": "dark" },          // also "language": "ru", "arguments": [...], "environment": {}
  ],
  "app": {
    "bundleId": "com.example.app",
    "arguments": ["-screen", "home"],           // launch arguments; "environment": {} too
    "settle": 2.5,                                       // seconds after launch
    "setup": { "state": "clean",                         // keep (default) | restore | clean: the app's data at each launch
               "permissions": { "photos": "grant" },     // simctl privacy: grant | revoke | reset
               "before": ["./seed.sh"],                  // shell commands before each launch (SIMULATOR_UDID, BUNDLE_ID)
               "openURL": "myapp://chart" },             // opened after the launch
    "prepare": [ { "tap": [364, 84] }, { "wait": 1.2 }, { "tap": [364, 84] } ]   // before recording
  },
  "touches": { "style": "glass", "preset": "project", "color": "4BA0FF", "scale": 1, "opacity": 1, "blur": 17, "speed": 2, "curve": "spring", "damping": 0.82 },
                                                         // preset "renders": pressed deeper, a small ring melting away
                                                         // or "style": "app" with "color", "alpha", "size" (pt)
  "steps": [                                             // screen points; get them with `showcase look`
    { "wait": 0.6 },
    { "id": "more", "tap": "More", "hold": 0.06 },     // a point [x, y], a label, or "#identifier"
    { "id": "search", "tap": "Search", "expect": ["Recent", "!More"] },   // on screen (or gone) afterwards
    { "waitFor": "!Loading", "timeout": 20 },          // on screen, or gone with "!"; 15 s by default
    { "id": "like", "doubleTap": "Photo" },
    { "id": "zoom", "pinch": { "at": "Photo", "from": 60, "to": 220, "rotate": 30, "duration": 0.8 } },   // the fingers' distance; also angle, hold, rest
    { "id": "allow", "tap": "Allow" },                 // a system alert's button too; for a bare point add "system": true
    { "button": "home" },                               // home | lock | volumeUp | volumeDown
    { "id": "tilt", "tilt": { "to": [10, -20], "duration": 1.2 } },   // pitch and roll through a fake CoreMotion; "response" for a spring
    { "id": "query", "type": "hello", "cps": 8 },       // typed into the focused field, caret hidden
    { "id": "hold", "press": { "at": [200, 400], "duration": 0.8 } },
    { "id": "scrub", "drag": { "from": [60, 395], "to": [335, 395], "hold": 0.35, "duration": 2.0, "rest": 0.3, "via": [[200, 380]] } },
    { "id": "scroll", "swipe": { "from": [200, 760], "to": [200, 260], "duration": 0.7 } }
  ],
  "video": {
    "size": [1920, 1920], "fps": 60,
    "background": "walt",                                // walt (the house style's, below); 4-Color Gradients: miniapp, voice, sharing;
                                                         // vivid, pastel, sage, warm, graphite, telegram; "RRGGBB"; or
                                                         // { "points": [{ "at": [x, y], "color": "RRGGBB" } ×4], "power": 2 };
                                                         // "walt" (navy → sky blue, saturation 1.15) or any
                                                         // { "stops": [{ "at": 0.05, "color": "00071B" }, …], "from": [0.5, 0],
                                                         //   "to": [0.5, 1], "saturation": 1.15 } (a linear gradient, sRGB)
    "frame": "path/to/phone.png",                        // a PNG with a transparent screen, "drawn", "none"; by default the iPhone picture in assets/frames, or a drawn frame
    "model": "iphone-18-pro", "modelVariant": "Black",   // a 3D phone (assets/models/*.usdz) that turns with the tilts; upright iPhones only
    "shadow": true,
    "frameTint": 0.35,                                   // the frame takes on the background's hue behind it (0: the PNG's own color)
    "lead": 1.0, "tail": 2.6, "maxIdle": 1.2,
    "camera": [
      { "framing": "top" },                              // top | bottom | full | custom ("scale": 0.9, "focus": [x, y] | "touch")
      { "framing": "full", "at": "scroll", "offset": -0.1, "move": 0.8 },   // at: start | end | <id> | <id>.end
      { "framing": "top", "at": "scroll.end", "offset": 1.0, "move": 0.8 }
    ],
    "speed": [                                           // capture seconds from an anchor, at a rate, eased over "ramp"
      { "at": "hold", "offset": 0.05, "duration": 0.8, "rate": 0.5, "ramp": 0.15, "interpolate": true }
    ],
    "loopCrossfade": 0.45, "loopMatch": true,
    "stutterRetakes": 2,                                 // takes recorded again when the capture stutters (from stutterThreshold, 80 ms)
    "color": "p3",                                       // default: Display P3 (the capture's gamut; smpte432 primaries); "srgb" for players that ignore color tags
    "motionBlur": 0,                                     // 1–100: motion blur on flicked lists (rigid fast motion) by VideoToolbox; with enough slowdown (8 at 100) from the captured frames
    "superResolution": true,                             // zoom-ins past 1.5x: the visible part upscaled by VideoToolbox
    "encoder": { "kind": "x264", "crf": 22, "preset": "fast", "profile": "main", "level": "5.1" },  // or "videotoolbox"
    "outputs": [                                         // more videos from the same pass, <name>-<output>.mp4
      { "name": "story", "size": [1080, 1920], "camera": [ { "framing": "full" } ] }   // also background, frame, shadow, frameTint, loopCrossfade, encoder
    ]
  }
}
```

The scene is checked before anything runs: unknown keys, values and anchors are listed together, with the closest
valid names. Defaults not in the scene come from its style, then from the code's neutral ones.

Framings keep a 1920 canvas's geometry: `full` leaves 90 px above and below the phone; `top`/`bottom`
show a 1300 px wide phone 90 px from the edge it hugs. A shot's move ends at its anchor plus offset.
