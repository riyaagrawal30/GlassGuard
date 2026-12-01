# phone_app/

The phone app that sends video to the GlassGuard server. Owner: Streaming and glasses lead (Aryan).

The native iPhone app is in `ios/` (Swift, SwiftUI). It finds the server on the Wi-Fi by itself, so you never type an address or accept a certificate warning.

## Use it

1. On your Mac: `python -m server.app --lan`. The `--lan` part matters: it lets phones connect and announces the server on the Wi-Fi.
2. On your iPhone, on the **same Wi-Fi** (or the Mac on your phone's hotspot), open **GlassGuard**. The Server row fills in by itself.
3. Tap **Start sending**. Switch to **What viewers see** to watch the blurred result come back, with how far behind it is.

The first time, iOS asks for **Camera** and **Local Network**. Allow both; Local Network is how the app finds the server. If you said no, turn them on in Settings → Privacy & Security.

### If it doesn't connect

The app's status line says why. The usual cases:

| What the app says | What's wrong | Fix |
|---|---|---|
| "Found your Mac, but the phone can't reach it…" / "…this Wi-Fi blocks the phone from connecting to it" | **Campus Wi-Fi**: it passes device announcements along but blocks connections between devices. Seen on UMD Wi-Fi on Dec 1. | Turn on **Personal Hotspot** on the iPhone, join it from the Mac, then **restart the server** (its address changes). Tested and working on Dec 1, including on an IPv6-only (T-Mobile) hotspot. |
| "Can't reach …" | Server not running, not started with `--lan`, or the phone is on a different network | Start `python -m server.app --lan`; put both on the same Wi-Fi or hotspot |
| Server row stays "Searching…" | Local Network permission is off, or announcements are blocked | Settings → Privacy & Security → Local Network → GlassGuard on; or Server → **Enter address…** |
| "…certificate doesn't match…" | The server's certificate changed (new network address) | Restart the server, then the app |

The server's terminal prints `Camera connected from …` the moment a phone gets through, so you can check from both sides.

To see the app's own log while it's plugged in (lines start with `[GlassGuard]`):

```bash
xcrun devicectl device process launch --console --terminate-existing --device <your iPhone> edu.umd.appdev.glassguard
```

Add `-- -glassguard-selftest` at the end to have the app start by itself as soon as it reaches the server. It sends the **test pattern** (never the camera) and shows "What viewers see", so you can check the whole path from the Mac without touching the phone. A normal launch from the home screen never does this.

**Some networks only hand out IPv6 addresses** (T-Mobile hotspots, for example). The server listens on IPv4 and IPv6, announces every address it has, and the app tries each one and keeps the first that answers, so this works without any setting.

## Direct mode: stream from the phone, no laptop

The switch at the top of the app picks **Through laptop** (above) or **Direct to Twitch/Kick**. In Direct mode the phone streams its camera straight to the platform, the way OBS would, with no laptop or GlassGuard server involved.

> ⚠️ **Nothing is blurred in Direct mode yet**, and there is **no sound** yet (video only). It proves the phone can stream on its own; blurring moves onto the phone later. Twitch test mode is on by default, so nothing goes public by accident.

1. Pick **Twitch** or **Kick**.
   - **Twitch:** the server address is filled in: `rtmps://live.twitch.tv:443/app`. That's the encrypted address, so the key isn't sent in the clear, and port 443 gets through campus networks that block RTMP's usual port 1935.
   - **Kick:** paste the **Stream URL** from Kick → Creator Dashboard → Settings → Stream URL & Key.
2. Type your **stream key** and tap **Save** (or just press Start; a typed key is saved automatically). It goes into the iPhone's Keychain (Apple's encrypted password store): never into a file, never printed, only ever sent to the platform. The box is cleared after saving.
3. Leave **Test mode** on (Twitch only: Twitch receives the video, but nobody can watch it), then **Start test stream**. Check it in Twitch's [Inspector](https://inspector.twitch.tv/).

How it works, with only Apple's own frameworks (no outside library):

| File | What it does |
|---|---|
| `DirectView.swift` | The mode switch, and the Direct screen. Switching modes hands the camera over, because only one part of the app can use it at a time. |
| `DirectStreamer.swift` | Camera → encoder → publisher. Skips frames, instead of queueing them, if more than about 2 s of video is waiting to go out, so viewers never fall behind. |
| `H264Encoder.swift` | The iPhone's hardware video encoder (VideoToolbox): H.264 Main, 720×1280, 30 fps, 2.5 Mbit/s, a keyframe every 2 s, no B-frames. |
| `RTMPPublisher.swift` | A minimal RTMP/RTMPS client: handshake, connect, createStream, publish, then video in 4096-byte chunks. Answers server pings and notices disconnects. |
| `StreamKey.swift` | Keeps the stream key in the Keychain. |

**Tested on Dec 1 on an iPhone 18 Pro**, streaming to a local test receiver (`ffmpeg -listen 1 -i rtmp://[::]:1935/live/selftest -f null -`, which decodes the video and throws it away). It decoded as H.264 Main, 720×1280, 30 fps for about 18 s: 30 fps, about 2.3 Mbit/s, 0 frames skipped. A server that wasn't running gave a clear "Can't reach the server" error. **Also tested on Dec 1 with a real Twitch key in Test mode:** Twitch answered "Publishing" and took 30 fps with 0 skipped frames, over both `rtmp://` (port 1935) and `rtmps://` (port 443), video only. **Not yet tested:** Kick, and a public (non-test) Twitch stream.

If Start shows an error, the reason is now written under the preview. The usual one on campus Wi-Fi is that port 1935 is blocked, which is why the default address is now `rtmps://…:443`.

Developer self-test, which streams to a receiver on the Mac without touching the phone. It uses the camera, but nothing is saved:

```bash
xcrun devicectl device process launch --console --terminate-existing --device <your iPhone> edu.umd.appdev.glassguard -- -glassguard-direct-selftest "rtmp://<mac address>:1935/live" selftest
```

**For the team:** CLAUDE.md says the stream key lives only in `.env`. With no laptop the phone has to hold it, so Direct mode keeps it in the Keychain. Agree on this before Direct mode is used for real.

## Install it on your iPhone (once a week)

You need Xcode (already on your Mac), your iPhone, and a cable. A free Apple ID is enough.

1. Plug the iPhone into the Mac and tap **Trust** on the phone.
2. Open the project: `open phone_app/ios/GlassGuard.xcodeproj`
3. Xcode → Settings → **Accounts** → **+** → Apple ID, and sign in with your own Apple ID.
4. In the left sidebar, click **GlassGuard** (blue icon) → target **GlassGuard** → **Signing & Capabilities** → **Team**: pick *(Your Name) (Personal Team)*.
   If Xcode says the bundle identifier is taken, change it to something unique, such as `edu.umd.appdev.glassguard.yourname`.
5. At the top of the window, pick **your iPhone** as the run destination, then press **▶ Run**.
6. The first time only:
   - The iPhone asks you to turn on **Developer Mode**: Settings → Privacy & Security → Developer Mode → On, then restart.
   - The app won't open until you trust yourself as the developer: Settings → General → **VPN & Device Management** → your Apple ID → **Trust**.

The app now has an icon on your home screen and opens like any other app. With a free Apple ID, Apple makes the install expire after **7 days**; plug in and press ▶ again to renew it. (A paid developer account, or TestFlight, removes that limit.)

To try it without a phone: in Xcode pick an **iPhone simulator** and press ▶. The simulator has no camera, so the app sends a moving test pattern instead.

## How it works (files in `ios/GlassGuard/`)

| File | What it does |
|---|---|
| `GlassGuardApp.swift` | Starts the app. Stops sending when the app goes to the background (iOS turns the camera off there anyway). |
| `ContentView.swift` | The one screen: status, camera or "What viewers see", server, quality, Start/Stop. |
| `RelayModel.swift` | The brain: takes each picture, shrinks it to the chosen quality, makes a JPEG, sends it. |
| `FrameSources.swift` | Where pictures come from: the phone camera, or a moving test pattern. **The glasses will be a third source here.** |
| `Connections.swift` | The WebSocket to the server: sends frames and receives the blurred preview, and checks the server's certificate. |
| `ServerFinder.swift` | Finds the server on the Wi-Fi with Bonjour (the same thing AirPrint uses). |
| `../GlassGuard-Info.plist` | Says which Bonjour service the app may look for, and allows local-network connections. |

**No delay builds up.** The server answers "ok" for every frame, and the app never has more than 2 frames unanswered. If the Wi-Fi is slow, the app skips frames instead of queueing them, so what the server gets is always recent. The camera also drops late frames itself (`alwaysDiscardsLateVideoFrames`).

**No certificate warning, but still safe.** The server's HTTPS certificate is self-made. When the server announces itself over Bonjour, it includes a fingerprint (SHA-256) of that certificate. The app connects only if the certificate it receives matches, so another device on the Wi-Fi can't pretend to be your server. An address typed in by hand has no fingerprint, so any certificate is accepted for it (fine for testing).

**Frame format (for the future glasses source, or another app):** one JPEG per binary WebSocket message to `wss://<server>:8000/ws/ingest`, waiting for the server's `ok`. Portrait frames are fine.

## Next: the glasses

The Ray-Ban Meta camera is only reachable through the Meta Wearables Device Access Toolkit. To add it:
1. Add the toolkit to the Xcode project.
2. Write a `GlassesSource: FrameSource` in `FrameSources.swift` that turns each glasses frame into a `CIImage` and calls `onFrame`.
3. Add it to the Source picker.

Nothing else changes: encoding, sending, the server and the dashboard stay the same.

## Without the app

The browser page `/relay` still works on any phone, but it needs the certificate warning accepted, and the page has to stay open in front.
