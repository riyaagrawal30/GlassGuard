# pipeline/

Owner: Streaming and glasses lead (Aryan).

The pipeline takes one frame and returns a frame that is safe to broadcast.

```
frame -> every detect(frame) in DETECTORS -> blur those boxes -> fail-closed gate -> safe frame
```

| File | What it does |
|---|---|
| `pipeline.py` | Calls every detector, blurs, and runs the **fail-closed gate**. Also holds `fixed_box_detect`, the demo "detector" for the first task, and the live stats (fps, p50/p95 latency, fail-closed count). |
| `blur.py` | Hides regions with a mosaic plus a soft blur. `blur_full()` hides the whole frame for the gate. |
| `publish.py` | Pushes safe frames to Twitch or Kick with ffmpeg (H.264, constant bitrate, 2-second keyframes). Reads the key from `.env` and never prints it. |
| `preview.py` | First task: webcam → pipeline → a window that OBS can capture. |
| `test_pipeline.py` | Tests that prove the gate never lets a raw frame through. |

## The fail-closed gate

`Pipeline.process(frame)` always returns a frame that is safe to show. It returns a **fully blurred** frame instead when:

| Status | When |
|---|---|
| `error` | a detector crashed, or returned something that is not a list of `(x1, y1, x2, y2, label)` |
| `late` | detection took longer than `frame_budget_ms` (500 ms by default), so the boxes may be in the wrong place |
| `invalid` | the frame is missing or broken (for example, a JPEG that does not decode) |
| `missing` | no new frame arrived in time (the server and the publisher both handle this) |

Each detector gets its own copy of the frame, so a buggy detector cannot change the image we blur.

## How teammates plug in

Each file in `detectors/` exposes `detect(frame)` and returns `[(x1, y1, x2, y2, label), ...]`. The pipeline already calls `faces`, `text_plates` and `red_team`; right now they are placeholders that return `[]`. When a detector is ready, nothing in `pipeline/` has to change. To add a new detector, add one line to `DETECTORS` in `pipeline.py`. Extra items after the label (for example a track ID) are passed through untouched.

## Run it

From the repo root, with the virtual environment active:

```bash
python -m pipeline.test_pipeline        # the gate tests
python -m pipeline.preview              # webcam + fixed blurred box in a window
python -m pipeline.preview --show-raw   # also a RAW window (never capture that one in OBS)
python -m pipeline.preview --test-pattern   # no camera needed
```

On macOS the first run asks for camera permission for your terminal app (System Settings → Privacy & Security → Camera). Press `q` in the window to quit.

## First task: stream the window through OBS to a test channel

1. Run `python -m pipeline.preview`. A window called **GlassGuard - blurred output** appears.
2. In OBS: Sources → **+** → **macOS Screen Capture**, Method: **Window Capture**, then pick *GlassGuard - blurred output*. Do not capture the RAW window.
3. Settings → Output → Streaming: encoder **x264** (or Apple VT H.264), Rate control **CBR**, Bitrate 3000–6000 Kbps, Keyframe interval **2 s**.
4. Settings → Stream:
   - **Twitch:** Service *Twitch*, then *Connect Account* or paste your key. To test without anyone seeing it, use *Use stream key*, add `?bandwidthtest=true` to the end of the key, and Twitch accepts the video without showing it.
   - **Kick:** Service *Custom…*. Server = the **Stream URL** and Stream Key = the **Stream Key** from Kick → Creator Dashboard → Settings → Stream URL & Key.
5. Start Streaming, then check it on the platform (Twitch Inspector shows bandwidth-test streams).

## Or skip OBS: publish straight from Python

Needs ffmpeg (`brew install ffmpeg`) and a filled-in `.env` (copy `.env.example`; set `STREAM_PLATFORM`, `RTMP_URL`, `STREAM_KEY`). For Twitch, `RTMP_URL` can stay empty and the default `rtmp://live.twitch.tv/app` is used. For Kick, paste the full Stream URL.

```bash
python -m pipeline.preview --publish          # Twitch: hidden bandwidth test
python -m pipeline.preview --publish --live   # really go live
```

The publisher writes frames at a steady 30 fps. When no new safe frame comes, it sends a blurred "hold" frame rather than freezing on, or guessing at, a frame.
