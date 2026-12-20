# Airtime for Mac

A native macOS app with the same features as the web app: SwiftUI, with AVFoundation for playback. It also fixes two problems the browser can't:

- **It remembers where each video is.** Opening a saved session opens its video directly. A bookmark follows the file when it's moved or renamed. If the bookmark can't find it, Airtime searches your video folders by content, so a renamed copy is found too. It only asks you to locate the file when it can't find it anywhere.
- **Sessions are files on your Mac.** They're stored as JSON in `~/Library/Application Support/Airtime`, so no browser can clear them and Time Machine backs them up. Unsaved work is written to a draft as you go and comes back after quitting or a crash.

Sessions use the web app's schema and fingerprints, so either app imports the other's exports. To move your sessions over, use **Export all** in the web app, then **Import backup** here.

## Run

```sh
macos/scripts/bundle.sh            # builds macos/build/Airtime.app
macos/scripts/bundle.sh --install  # and copies it to /Applications
open macos/build/Airtime.app
```

To keep the copy in `/Applications` (and so in Spotlight) up to date with `main`:

```sh
macos/scripts/autobuild.sh install     # once
macos/scripts/autobuild.sh uninstall
```

A launchd job checks `origin/main` every 5 minutes, in its own clone under `~/.local/share/airtime-autobuild`. When a merge changes `macos/`, it builds and installs the app and posts a notification. While Airtime is open, it waits to install. The log is `~/.local/share/airtime-autobuild/autobuild.log`.

The app needs macOS 26 or later and Xcode 26 or later. `swift run Airtime [video]` also works for quick checks.

## Marking and review

Open a video or drag it into the window. Use **←** and **→** to step, **M** to mark the suggested step or edit a mark, and **T** or **L** to choose the mark yourself. Press **V** to move the controls below the video when you need to see the bottom of the picture.

Click the flight time or press **J** to compare the marked frames. Each picture goes back to its mark. **A** switches between video and results. Use **Session Info** to change the jump type, recording date, slow-motion factor, title or notes. **⌘S** saves the session.

## Scrubbing and stepping

Each paused frame comes from an exact seek (zero tolerance either side) to the middle of a frame in the file's own frame table. That table is `VideoTiming`, a port of `frameRate.ts`, so variable frame rate, slow-motion pre-rolls and trims behave exactly as on the web. Steps never queue up: while a seek is decoding, a new request only replaces the next target.

Some moves use something faster than an exact seek:

- **Stepping back** uses AVFoundation's own frame stepping, which keeps recently decoded frames. On long-GOP footage this takes about 1.4 ms, where decoding from the previous keyframe takes 60–90 ms.
- **Timeline drags** decode frames on demand directly from the file with VideoToolbox (`FrameDecoder`) and display their hardware `IOSurface` zero-copy over `AVPlayerLayer` while `AVPlayer` settles. There is no background scrub cache or JPEG transcode: forward sweeps stream sequentially through the open session, backward drags skip non-reference B-frames and keep a tiny active-playhead `CVPixelBuffer` ring (cleared immediately on playback or close).

Measured with `frame-check --bench` (Apple M1 Max, 0 s build):

| File                 | Step forward | Step back | On-demand sweep (fwd) | On-demand sweep (back) |
| -------------------- | ------------ | --------- | --------------------- | ---------------------- |
| 1080p H.264, 60 fps  | 4.1 ms       | 0.2 ms    | 3.5 ms                | 8.7 ms                 |
| 1080p H.264, 240 fps | 4.4 ms       | 0.2 ms    | 5.6 ms                | 19.6 ms                |
| 4K HEVC, 60 fps      | 1.2 ms       | 0.4 ms    | 8.6 ms                | 33.0 ms                |

The first backward step after moving forward is slower (about 70–130 ms), because AVFoundation has to build up its cache of recent frames.

## Checks

```sh
cd macos
swift test                         # the port against the web app's own output
swift run -c release frame-check   # decoded-frame oracle
swift run -c release frame-check --bench clip.mov
```

- **`swift test`** checks the Swift port against `Tests/AirtimeKitTests/golden.json`. `scripts/golden.ts` writes that file by running the web app's TypeScript on the shared fixtures. It covers:
  - frame tables and fingerprints for every fixture video
  - 160 generated mark sequences on constant and variable timings, for every jump type
  - an export file and the trends built from it

  After changing frame, mark or export logic in `src/lib`, run `bun macos/scripts/golden.ts` from the repo root and commit the result; `git diff --exit-code macos/Tests/AirtimeKitTests/golden.json` should then be clean.

- **`frame-check`** is the native counterpart of `tests/frame-stepping`. It drives the player through every barcode fixture: walking every frame forward and back, held-key bursts, random jumps, a drag, pause-then-step, and reopening a file. After each move it reads back the picture AVFoundation decoded and compares its barcode with ffmpeg's. It also checks the playhead sits inside the right frame, that nothing older flashes back, and that every frame decoded on demand by `FrameDecoder` matches its barcode.

### Looking at the UI without taking focus

`AIRTIME_SCRIPT=steps.txt` makes the app run a script of steps and render its own window to PNG files. It uses ScreenCaptureKit to capture only its own window, including the video and Liquid Glass. It falls back to drawing the views and decoded frame if that capture is unavailable. This needs no screen recording permission, and the app never comes to the front. `AIRTIME_DATA_DIR` keeps test sessions away from your real ones.

```text
appearance light
size 1280x760
import ../src/lib/session/fixtures/export-v3.json
open /tmp/airtime-test/clip60.mp4
key ....................t............l
wait 400
snap /tmp/airtime-shots/player.png
key j
wait 500
snap /tmp/airtime-shots/detail.png
appearance dark
key a
snap /tmp/airtime-shots/results.png
quit
```

```sh
AIRTIME_SCRIPT=steps.txt AIRTIME_DATA_DIR=/tmp/airtime-data macos/build/Airtime.app/Contents/MacOS/Airtime
```

`Sources/Airtime/DebugScript.swift` lists every step.

## Layout

```text
Sources/AirtimeKit/     frame math, marks, guide, sessions, export/import, trends, store (no UI)
Sources/AirtimePlayer/  VideoPlayer (AVFoundation) and on-demand VideoToolbox FrameDecoder
Sources/Airtime/        the SwiftUI app
Sources/frame-check/    decoded-frame oracle and benchmark
Tests/AirtimeKitTests/  golden comparisons with the web app, store round trips
scripts/                bundle.sh, make-icon.swift, golden.ts
```
