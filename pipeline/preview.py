"""Live preview: webcam -> pipeline -> a window showing ONLY the blurred output.

Owner: Streaming and glasses lead (Aryan). This is the Nov 24 first task:
"Show the webcam in a window with a fixed blurred rectangle, then capture that
window in OBS and stream it to a test channel."

In plain words: open the camera, send every frame through the same pipeline the
server uses (with the fixed demo box switched on), and show the result in a
window called "GlassGuard - blurred output". OBS captures that window and streams it.
Because the window only ever shows the gate's output, OBS can never see a raw frame.

Run from the repo root:
    python -m pipeline.preview                 # webcam 0, fixed box on
    python -m pipeline.preview --show-raw      # also open a RAW window (never capture it in OBS)
    python -m pipeline.preview --video clip.mp4  # use a recorded clip instead of the webcam
    python -m pipeline.preview --test-pattern  # moving test image, no camera needed
    python -m pipeline.preview --publish       # also push straight to Twitch/Kick with ffmpeg (needs .env)
Press q or Esc in the window to quit. Nothing is saved to disk.
"""

import argparse
import time

import cv2
import numpy as np

from pipeline.pipeline import DEFAULT_ENABLED, Pipeline

OUTPUT_WINDOW = "GlassGuard - blurred output"
RAW_WINDOW = "RAW - DO NOT CAPTURE"


def test_pattern(t, width=1280, height=720):
    """A moving synthetic image (fake "face" and "plate"), so anyone can test without a camera."""
    img = np.zeros((height, width, 3), np.uint8)
    img[:] = (60, 90, 40)
    for x in range(0, width, 80):
        cv2.line(img, (x, 0), (x, height), (80, 120, 60), 1)
    cx = int(width / 2 + width / 3 * np.sin(t))
    cv2.circle(img, (cx, height // 2), height // 6, (150, 180, 230), -1)                   # "face"
    cv2.putText(img, "ABC 1234", (width // 10, height - 60), cv2.FONT_HERSHEY_SIMPLEX, 2,  # "plate"
                (255, 255, 255), 4)
    cv2.putText(img, time.strftime("%H:%M:%S"), (20, 50), cv2.FONT_HERSHEY_SIMPLEX, 1.2, (255, 255, 255), 2)
    return img


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--camera", type=int, default=0, help="webcam index (default 0)")
    ap.add_argument("--video", help="play a video file instead of the webcam")
    ap.add_argument("--test-pattern", action="store_true", help="use a synthetic moving image")
    ap.add_argument("--no-demo-box", action="store_true", help="turn the fixed blurred rectangle off")
    ap.add_argument("--show-raw", action="store_true", help="also show the raw camera in a second window")
    ap.add_argument("--strength", type=int, default=6, help="blur strength 1-10 (default 6)")
    ap.add_argument("--publish", action="store_true", help="stream to Twitch/Kick with ffmpeg using .env")
    ap.add_argument("--live", action="store_true",
                    help="with --publish on Twitch: really go live (default is a hidden bandwidth test)")
    ap.add_argument("--max-frames", type=int, default=0, help="stop after N frames (for testing)")
    ap.add_argument("--no-window", action="store_true", help="do not open windows (for testing)")
    args = ap.parse_args()

    enabled = dict(DEFAULT_ENABLED, demo_box=not args.no_demo_box)
    pipeline = Pipeline(enabled=enabled, blur_strength=args.strength)

    cap = None
    if not args.test_pattern:
        cap = cv2.VideoCapture(args.video if args.video else args.camera)
        if not cap.isOpened():
            raise SystemExit("Could not open the camera. On macOS, allow camera access for your terminal app in "
                             "System Settings > Privacy & Security > Camera, or try --camera 1 or --test-pattern.")

    publisher = None
    if args.publish:
        from pipeline.publish import Publisher, load_stream_config
        config = load_stream_config()
        print(f"Publishing to {config.platform} ({'LIVE' if args.live else 'test mode'})")
        publisher = Publisher(config, twitch_bandwidth_test=not args.live)
        publisher.start()
        if publisher.state == "error":
            raise SystemExit(f"Could not start publishing: {publisher.error}")

    if not args.no_window:
        cv2.namedWindow(OUTPUT_WINDOW, cv2.WINDOW_NORMAL)
        if args.show_raw:
            cv2.namedWindow(RAW_WINDOW, cv2.WINDOW_NORMAL)

    start, n, last_print = time.monotonic(), 0, 0.0
    try:
        while True:
            if cap is None:
                raw = test_pattern(time.monotonic() - start)
                time.sleep(1 / 30)
            else:
                ok, raw = cap.read()
                if not ok:
                    if args.video:  # loop the clip
                        cap.set(cv2.CAP_PROP_POS_FRAMES, 0)
                        continue
                    raw = None      # camera hiccup -> the gate shows a hold frame
            result = pipeline.process(raw)
            if publisher:
                publisher.send(result.frame)

            if not args.no_window:
                cv2.imshow(OUTPUT_WINDOW, result.frame)
                if args.show_raw and raw is not None:
                    cv2.imshow(RAW_WINDOW, raw)
                if cv2.waitKey(1) & 0xFF in (ord("q"), 27):
                    break

            n += 1
            if time.monotonic() - last_print > 2:
                s = pipeline.stats.snapshot()
                extra = f" | stream {publisher.status()['state']}" if publisher else ""
                print(f"{s['fps']:5.1f} fps | p50 {s['latency_p50_ms']} ms | p95 {s['latency_p95_ms']} ms"
                      f" | fail-closed {s['fail_closed_total']}{extra}")
                last_print = time.monotonic()
            if args.max_frames and n >= args.max_frames:
                break
    finally:
        if cap is not None:
            cap.release()
        if publisher:
            publisher.stop()
        cv2.destroyAllWindows()


if __name__ == "__main__":
    main()
