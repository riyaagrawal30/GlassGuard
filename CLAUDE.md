Project: GlassGuard, a live-stream privacy blurrer for IRL streamers.
Every detector is a function detect(frame) that returns boxes to blur.
Use pretrained models first, then fine-tune. Never store raw frames.
Never read or print the Twitch or Kick stream key; it lives in .env only.
Explain each new file in plain language when you create it.
Keep main runnable. Work on your own branch.
