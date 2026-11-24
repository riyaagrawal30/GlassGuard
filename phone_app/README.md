# phone_app/

Native app that relays Ray-Ban Meta glasses video to the backend over WebSocket, using the Meta Wearables Device Access Toolkit (developer preview).
Open question: iOS (Swift) or Android (Kotlin).

Owner: Streaming and glasses lead.

## Today: the installable web app (works on any phone)

The phone app currently lives at `/relay`, served by the backend (its code is in `dashboard/relay.html` and `relay.js`). It sends the **phone's own camera**, which is the phone-camera fallback the product doc requires.

1. On the laptop: `python -m server.app --lan`. It prints an `https://<ip>:8000/relay` address.
2. On the phone, on the same Wi-Fi or the laptop's hotspot, open that address and accept the certificate warning.
3. Tap **Start** and allow the camera.
4. To make it an app: iPhone Safari → Share → **Add to Home Screen**. Android Chrome → ⋮ → **Install app**. It then opens full-screen from the home screen like a normal app.

The laptop's own webcam works the same way: open `http://localhost:8000/relay` there.

## Next: the native glasses app

The Ray-Ban Meta camera is only reachable from a native app built with the Meta Wearables Device Access Toolkit, so the web app cannot read the glasses. The native app only needs to do what `relay.js` already does:

- Get frames from the glasses (up to 720×1280, 2–30 fps, over Bluetooth). The toolkit's mock device works without glasses.
- Encode each frame as JPEG.
- Send it as **one binary WebSocket message** to `wss://<server>:8000/ws/ingest`, then wait for the server's `ok` before sending the next one, so frames never pile up.

The server does not care whether a frame came from the web page, the native app, or `server/fake_phone.py`, so nothing on the backend changes when the native app arrives. The team still has to decide between Swift and Kotlin.
