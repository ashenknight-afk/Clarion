# Clarion

Native macOS app (Swift 5.9+, SwiftUI, AVFoundation, Metal/MetalFX, VideoToolbox) that live-displays
a console feed from a USB HDMI capture card with the lowest latency possible. No third-party
dependencies, no drivers, sandboxed. macOS 14+, Apple Silicon first, Intel must still work.

- Frame path and what has been built: `docs/PLAN.md`. User-facing usage: `README.md`.
- Build: `xcodebuild -project Clarion.xcodeproj -scheme Clarion -derivedDataPath build build`. Shareable universal app: `scripts/export.sh`.
- Open `Clarion.xcodeproj` (Xcode 16+). It uses synchronized folders: any file in `Clarion/` is in the target automatically.
- `Config/` holds Info.plist and entitlements. It is referenced only by build settings, so it is not compiled.

## Latency rules (do not regress)
- Capture uncompressed (YUY2/UYVY, then 420v: see the MS2130 numbers below). MJPEG only when the user picks it.
- `alwaysDiscardsLateVideoFrames = true`; frames are handled on a dedicated `.userInteractive` serial queue.
- Zero copy: CVPixelBuffer → CVMetalTextureCache → MTLTexture. No CPU copies, no CIImage.
- Max 1 frame in flight; CAMetalLayer `maximumDrawableCount = 2`, `framebufferOnly = true`. The capture thread never
  draws: it leaves the frame for `presentQueue`, which waits for a drawable and only then takes the newest frame
  (`presentPendingFrame`). Choosing the frame first and then waiting cost a refresh or more on a capture card, whose
  clock isn't the display's (MS2130, 1080p60, V-Sync on: 81–89 ms → 60–72; in the app 63). With V-Sync off there is
  no wait at all (31 ms reported, but `presentedTime` is then the handover, not the glass).
  A source as fast as the display can also settle into waiting for a drawable on every frame, and deeper queue states
  than that (67–87 ms seen). After 30 such frames `presentPendingFrame` leaves one frame out, which usually moves it to
  the state where a drawable is free on arrival (55–66 ms over six runs; it depends on the phase between card and
  display, and at some phases the wait comes straight back, so retries back off to 30 s).
  Tried and dropped: sleeping after `nextDrawable` to draw nearer the compositor's cut-off. Its gain came only from
  the sleep emptying the queue once, which the left-out frame does without guessing the cut-off (drawing 2 ms before
  the vblank missed it: 67 ms).
  The card's YUY2 mode arrives ~6 ms sooner than 420v (19.7 vs 25.8 ms after its timestamp) and runs a little under
  60 fps, so its queue empties by itself: 43–60 ms, sawtooth, as the phase drifts.
  Exception: frame generation uses 3 drawables and presents from `presentQueue`, never blocking the capture thread
  (measured on M3: 2 drawables or presenting on the capture thread gives 30 fps in → only ~40 out). When it can't
  interpolate (source already fast, unsupported size) frames take the normal direct path.
  Don't use `CAMetalDisplayLink`: it picks frames 3 refreshes ahead (+30–45 ms) and any other `nextDrawable` then throws.
- Frame generation's delay is held down by `Renderer.LatencyGovernor`: output is made at least as fast as the screen
  shows it, so a queued frame never drains by itself (M3, 60 Hz: 87–112 ms without it, ~55–78 with). It empties the
  queue once to learn the floor, then skips single generated frames when the delay's 20th percentile is a refresh above
  it. Lessons from a real Remote Play stream: judging one skip by "did the delay fall" fails with a full queue; judging
  by the average delay over-skips (6–18 frames/s), because streams deliver ~15% of frames a refresh early or late and
  each early one queues its neighbours briefly.
- No in-between frame when two real frames are under 1.5 refreshes apart (no refresh to show it in), unless the
  display queue is empty and `steadyFrameGeneration` is on: then it may wait there to cover the next late frame
  (real stream: empty refreshes 2.8 → 0.9 a second, typical delay still 61 ms).
- Tried and dropped: two in-between frames (⅓, ⅔) for a frame that arrives a refresh late. A queue model predicted no
  empty refreshes; on screen it was worse (54–58 fps at ~85 ms with drops vs 56–60 at ~50), since three presents in a
  row exceed CAMetalLayer's three drawables and the present thread blocks. Models of the display queue are optimistic.
- The real frame follows its generated frame by whole refreshes minus a quarter (`hold`), never by the smoothed half
  period: 17–18 ms on a 60 Hz screen means two refreshes, pairs then take three, and the queue saturates. Stage timing on
  the real stream after this fix: 3 ms handover + ~10 ms drawables + ~48 ms from commit to screen = 60 ms, steady. Don't remove any of this or "fix" the occasional skipped frame.
- "Timing" (`FrameTiming`, card only, Balanced by default) takes refreshes off `hold`. M5 Max, 240 Hz, MS2130 YUY2,
  30 fps game, Full, two runs each: Smoothest 58.2 ms, one refresh sooner 54, Balanced (two) 50, Least delay (three)
  45.7; 60 fps shown, no drops. Bypassing the governor there changed nothing (58.3, no skips).
- Tried and dropped: 120 and 240 fps from a 30 fps game (three and seven in-between frames). They ran (120 at 720p
  119 fps, 65 ms; 120 at 1080p 112–117, 83 ms; 240 at 720p 238, 84–88 ms at 90% GPU load; against 60 at 50 ms), but the
  owner found the game unplayable on both. One `process` call on an M5 Max: 1080p 1/3/7 frames 12–15/29/61 ms, 720p
  6/16/25.
- Window mode (W, `VideoWindowController.show(on:windowed:)`) costs no delay: M5 Max, 240 Hz, Full, Least delay, 45.9 ms
  in a window against 46.6 full screen. It keeps 16:9, and can't be resized while recording (a file has one size).
- A window that is fully covered gets no frames on screen: `presentedTime` is 0 for all of them, which once read as
  34,727 drops. `setOnScreen` keeps those out of the count.
- Holes (`holeFragment`): what motion brings in from past the picture's edge is part empty in a generated frame, which is
  green. Six drawn motions of a Forza picture: Cb + Cr never under 216 (of 510) in real frames, down to 9 in holes, all
  within 130 px of the edge. Those pixels, and one chroma pixel round them, come from the real frame: none left on a CPU
  copy of the test, 1% of the picture touched. Not yet confirmed in a fast game on the card.
- Of the 11.3 ms from a frame's arrival to its in-between frame being ready (same setup), `VTFrameProcessor` takes nearly
  all: converting, the still map and the lock are ~0.35 ms together. Tried and dropped: converting once instead of twice
  at Full, and the still map on a queue of its own: 0–0.5 ms, within the noise.
- Capture card + frame generation (MS2130, 30 fps game, Fast): floor about 80 ms = the direct path plus one refresh.
  Full (1080p) with MetalFX upscaling costs ~10 ms more than Fast (23 vs 12 ms GPU a frame) but keeps 60 fps, at
  1440p30 too (32 ms GPU, 120 ms). Numbers like "40 fps out at 130 ms" came from two copies sharing the card and GPU:
  close the app before measuring with a harness. V-Sync
  off makes frame generation worse (83–96 ms with drops): its pacing relies on `present(afterMinimumDuration:)`.
  "Steadier motion" is forced off for a card (no late frames to cover).
  Tried and dropped: a governor margin of 0.6 refresh when steady is off, to clear a single queued frame. The delay
  also moves by up to a refresh as the card's phase drifts against the display, which that margin reads as a queue:
  it skipped constantly (recordings: 46–56 fps shown, 4–9 hitches a second, against 60 and none with refresh + 3).
  Same cause, second bug: the governor used to hold its skip share while the delay sat between 0.6 and 1 margin above
  the floor. A card whose phase parks the delay in that band kept half the generated frames out for good (recording:
  46 fps for 40 s). The share now always decays there, and "skipping doesn't help" is concluded after 4 s, not 8.
- `RepeatDetector` learns the stream's real/repeat rhythm per refresh slot (Remote Play: real frames change 0.20–0.36,
  touched-up repeats 0–0.13 on the probe scale). A fixed "30% of a real frame" rule let enough repeats through to read
  a 30 fps game as 32–40 fps.
- Still-pixel lock (`updateStillness` / `lockStill`): pixels unchanged for 5 real frames are taken from the real frame
  in generated frames, at the real frame's size. Fewer than ~4 frames locks moving texture by coincidence and costs detail.
  The lock compares real frames at full size, so a 4:2:2 capture is repacked to a full-size 420v copy for it. On the
  interpolator's 720p copy (Fast) a crosshair's thin lines mix with the moving background, never count as still, and
  vanished from every generated frame (MS2130, YUY2). On the card, Fast: delay unchanged (74–89 ms against 76–89),
  GPU time 17.6 ms against 12.8 from a four-day-older build (video harness, same code otherwise: 20.5 against 20.2).
- The lock takes a still pixel only when it is worth it (`stillEdgeFragment`): beside an edge whose other side is still
  too, or within a few pixels of one (read from a coarser level of the same map), or on a thin still line with moving
  picture both sides. Still alone isn't enough: flat sky and dark background hold still through a pan, and a post or a
  power line crossing them sits, in the generated frame, on pixels that were background in both real frames. Taking
  those from the real frame ate the post and cut the lines into dashes (GTA at night, Full; offscreen test on the
  recording: post eaten without the rule, whole with it; a drawn crosshair, outlined or plain, and overlay text stay
  crisp either way, in a fast turn too). Idea from Veyra's HUD lock, written from its description, not its code.
- The interpolator works in blocks of 16 and half fills what is past the last whole block: at 1080 rows the bottom 8
  flickered green in generated frames. `lockStillFragment` takes that strip from the real frame. Testing for empty
  (near-zero) pixels did nothing: they are mixed with real ones.
- Crosshair hold (`crosshairMask` / `fillCrosshair`, off by default): the interpolator drags a still crosshair along
  with the moving picture, leaving copies beside it on pixels the lock doesn't touch. The crosshair is painted out of
  the interpolator's input (centre zone only, drawn over the usual input) and the lock lays it back with its edge.
  A crosshair pixel is one that has stayed within 24 (of 255) of the value it settled at for 8 real frames and stands
  out by 60 from the picture within 6 px both sides one way and 40 px the other. Don't go back to either earlier test:
  - "Still by the lock's rule (4 of 255), with moving picture near": a game's crosshair lets some picture through, so
    on a bright wall its pixels stopped being still. First recording on the card (GTA, Full): during a fast turn a bar
    was missing from about one generated frame in ten. On that recording's real frames the test below marks all three
    bars through the whole turn.
  - "Roughly still, with changing picture near": in a dark, even picture a few changing pixels make everything look
    thin. On real frames it marked 10–25% of the zone. A drawn test picture didn't show this; real frames did.
  With the camera at rest thin bright lines of the scenery pass the test too; they come from the real frame, which is
  what they look like anyway, and are let go when they move. Drawn reticle over a 12 px/frame pan, error beside it
  above a pan without one: Fast 1.16 → 0.2, Full 0.39 → 0.1; on the reticle 13.4 → 1.0, see-through reticle 17.1 → 1.2.
  A pan with no reticle: Fast 2.06 → 2.13, Full 0.43 → 0.54 (a drawn picture of flat shapes; real frames mark far less).
  GPU time +0.1–0.2 ms. Don't run a harness on the GPU while the owner is playing: it took the app from 24 to 31 ms a
  frame and 60 to 46 fps (second recording).
- GPU overload: with two frames' frame-generation work unfinished, in-between frames pause (30 real frames, doubling
  to 480, reset after 300 clean ones). Without it the work queue only grows: Full on a slowed M3 Air went to 2–12 fps
  at 319 ms, and to 0 fps with a second app on the GPU. Paused, it shows 30 fps at the direct path's delay.
- Scene cuts (`FrameProbe.isCut`): no in-between frame across a cut, the real frame is shown on its own. A cut needs
  both a mean probe change over 30% and over half the samples at another brightness. Recordings (20 min): the two
  cuts scored 0.38/0.93 and 0.45/0.98; lightning and hit flashes reached 0.23/0.74, a tumbling car 0.22/0.30. Either
  test alone would fire on those. Two similar-looking shots still get interpolated.
- The stats' GPU line ends in a load figure: GPU time for one source frame over the time to the next one. With frame
  generation the time now includes drawing the in-between frame, which the old figure left out. Neither this nor the
  cut check has run on the card yet: both were built while the app was in use.
- `VTFrameProcessor` can't be restarted after `endSession` (crashes in `process`): make a new one per session.
- Hide the SwiftUI overlay view entirely when nothing is shown, so nothing is composited over the video.
- When nothing needs it, keep the single-pass path (conversion straight into the drawable). Extra passes only for upscale/sharpen.
- Screenshots and recording (`Recorder`) get frames through `Renderer.setFrameSink`. The sink is set only while one of
  them wants frames; the picture is then drawn into a BGRA buffer and copied to the drawable (one extra pass). Never leave it set.
- The live stream (`Broadcaster`) runs on its own queue: nothing of it on the capture thread or `presentQueue`. It takes
  frames through the same `setFrameSink` as the recorder; the sink is unset when neither wants frames.
- While live, the stats overlay is drawn on a copy (`sharesFrames`), so it can be in a recording and never in the stream.
- Hardware H.264 encoder only, no software fallback. It ignored bitrate caps on an M3; the broadcaster holds the
  bitrate by skipping frames.
- Stream keys live only in `StreamKeyStore`'s files (0600, the app's own folder): never in UserDefaults, logs or
  error text. Not the keychain: an ad hoc build is asked for the login password after every rebuild.
- The latency test's square is drawn into the picture the sink gets, so it is unavailable while live: L is ignored,
  the toggle is disabled, and going live turns it off. Don't solve this in Renderer's frame paths.
- A broken encoder session is rebuilt inside `StreamVideoEncoder` (at most every 2 s, given up after 10 s); the rate
  guard is untouched by it apart from forgetting the frames lost with the old session.
- The LIVE badge goes through `updateOverlayVisibility` like the other badges: the overlay view stays hidden when
  nothing is shown. Its timer exists only while live.
- Frame generation APIs are macOS 26+: keep them behind `#available` (the interpolator is stored untyped in Renderer) and hide the toggle when unsupported.

## Checking changes without Xcode
Type-check: `swiftc -typecheck -parse-as-library -swift-version 5 -sdk $(xcrun --show-sdk-path) -target arm64-apple-macos14.0 Clarion/*.swift`
(repeat with `x86_64-apple-macos14.0` for Intel). Shaders can be checked with `MTLDevice.makeLibrary(source:)`.
Stream checks: `scripts/check-stream.sh` must print `all checks passed`. Settings view state lives in an ObservableObject,
not `@State`, because plain swiftc can't type-check `@State` with this SDK.
