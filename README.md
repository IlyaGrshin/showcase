# showcase

App demo videos from the iOS Simulator: one scene file in, a 1920×1920, 60 fps MP4 out, with drawn touches, camera moves
and a seamless loop.

## Install

Needs a Mac with Apple silicon, macOS 26, Xcode with an iOS simulator, and ffmpeg (`brew install ffmpeg`).

```sh
git clone https://github.com/IlyaGrshin/showcase.git
cd showcase
zsh install.sh
```

The script checks what's needed, builds the tool and links two things to this folder: the `showcase` command
(`~/.local/bin`) and the Claude Code skill (`~/.claude/skills`). Then, once, with Xcode open:

```sh
showcase approve path/to/Any.xcodeproj   # Xcode asks to allow showcase: say yes
```

If showcase later says it isn't approved (after Xcode restarts, say), run that again.

To update: `git pull && zsh install.sh`. To remove: delete the two links and this folder.

## Use

**With Claude Code:** in your app's project, start a new session and say what the video shows. Claude finds the elements,
writes the scene, records, checks and sends the video.

```
/showcase Starts on Home. Open Search, type "coffee", scroll the results, go back.
```

**By hand:** write a scene, boot a simulator with your app installed, and run `showcase make scenes/demo.json`.

```json
{
  "name": "demo",
  "app": { "bundleId": "com.example.app" },
  "steps": [
    { "wait": 0.3 },
    { "id": "open", "tap": "Search", "expect": "Recent" },
    { "wait": 1 },
    { "id": "scroll", "swipe": { "from": [200, 760], "to": [200, 260] } },
    { "wait": 1.4 }
  ],
  "video": {
    "camera": [
      { "framing": "top" },
      { "framing": "full", "at": "scroll", "offset": -0.1 }
    ]
  }
}
```

The video, its report and a contact sheet land in `scenes/<name>/`, the takes in `scenes/<name>/takes/`. `scenes/` isn't
in the repository. Camera, speeds and look can be changed without recording again: `preview` shows them live, `render`
writes the file.

## Commands

| Command | |
| --- | --- |
| `make <scene> [--draft] [--variant V]` | record, then render (every variant, or one) |
| `record <scene> [--variant V]` | one take (recorded again on a touch-count mismatch or a stutter) |
| `render <scene> [--take DIR] [--variant V] [--draft] [--watch] [--encoder E] [--out FILE]` | render the latest or a given take, every output |
| `preview <scene> [--take DIR] [--variant V] [--output NAME]` | play the take as composed; space, ←/→, drag the timeline; recomposes on save |
| `check <scene> [--take DIR] [--variant V]` | the take's plan without rendering: kept stretches and rates, stutters, loop |
| `look [--do "<command or step JSON>"] [--find LABEL]… [--summary] [--simulator X]` | the screen's UI hierarchy with hitPoints (or only the found elements' points) and a screenshot path, after an optional action |
| `launch <scene> [--variant V]` | launch the app as a take would (arguments, touch dylib, preparation) and print its first screen |
| `explore <scene> [--full] [--variant V]` | play the scene step by step on a fresh launch and list the screen's elements after each step (missing elements are reported with similar labels and skipped) |
| `sheet <video> [--every S]` | contact sheet |
| `clean <scene> [--keep N]` | delete the scene's failed and stuttering takes and outdated element points; `--keep`: also all but the N newest takes |
| `approve [project]` | open a project through the bridge so Xcode asks to approve showcase |

With several variants, `--out demo.mp4` gives `demo-<variant>.mp4`.

## More

- [Scene format](docs/scene.md): every step, setup and video option
- [How it works](docs/internals.md): recording, timing, rendering, debugging
- Phone pictures: Apple's aren't in the repository, so the phone's frame is a plain drawn one. For a real one, put a PNG with
  a transparent screen at `assets/frames/iphone-18-pro-black.png` (Apple's Design Resources have them), and for a phone in 3D
  (`video.model`) a `.usdz` into `assets/models/`
- `styles/`: look and pace shared by scenes (`house` by default, `neutral`)
- `swift test`: unit tests, no simulator needed. `Tests/live/install.sh` installs a small app for trying every kind of step
