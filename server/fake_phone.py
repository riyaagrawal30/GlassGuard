"""Pretends to be the phone app: sends frames to the server over the same WebSocket.

Owner: Streaming and glasses lead (Aryan).

In plain words: useful when no phone or glasses are around (the product doc asks for a
mock device). It sends either a moving test image or a recorded clip, as JPEGs, to
/ws/ingest, just like the relay page and the future native glasses app.

Run (with the server already running, from the repo root):
    python -m server.fake_phone                     # moving test pattern
    python -m server.fake_phone --video clip.mp4    # a recorded clip (e.g. the backup demo)
    python -m server.fake_phone --url wss://10.0.0.5:8000/ws/ingest   # a server started with --lan
"""

import argparse
import asyncio
import ssl
import time

import cv2
import websockets

from pipeline.preview import test_pattern


async def run(url, video, fps, seconds):
    cap = cv2.VideoCapture(video) if video else None
    ssl_ctx = None
    if url.startswith("wss://"):  # our dev certificate is self-made, so skip checking it
        ssl_ctx = ssl.create_default_context()
        ssl_ctx.check_hostname = False
        ssl_ctx.verify_mode = ssl.CERT_NONE
    async with websockets.connect(url, ssl=ssl_ctx, max_size=None) as ws:
        print(f"connected to {url}, sending {fps} fps (Ctrl+C to stop)")
        start, sent = time.monotonic(), 0
        while not seconds or time.monotonic() - start < seconds:
            if cap is not None:
                ok, frame = cap.read()
                if not ok:
                    cap.set(cv2.CAP_PROP_POS_FRAMES, 0)
                    continue
            else:
                frame = test_pattern(time.monotonic() - start, 720, 1280)  # portrait, like the glasses
            ok, jpg = cv2.imencode(".jpg", frame, [cv2.IMWRITE_JPEG_QUALITY, 75])
            await ws.send(jpg.tobytes())
            await ws.recv()  # wait for the server's "ok"
            sent += 1
            await asyncio.sleep(max(0, start + sent / fps - time.monotonic()))
        print(f"sent {sent} frames")


def main():
    ap = argparse.ArgumentParser(description="Send fake phone frames to the GlassGuard server")
    ap.add_argument("--url", default="ws://localhost:8000/ws/ingest")
    ap.add_argument("--video", help="video file to send instead of the test pattern")
    ap.add_argument("--fps", type=int, default=15)
    ap.add_argument("--seconds", type=float, default=0, help="stop after this many seconds (0 = forever)")
    args = ap.parse_args()
    try:
        asyncio.run(run(args.url, args.video, args.fps, args.seconds))
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
