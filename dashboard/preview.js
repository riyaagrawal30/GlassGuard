// Live preview client for the dashboard. Owner: Aryan.
//
// In plain words: ask the server "next", get the newest blurred frame (and the raw one),
// show it, then ask again. Only one frame is ever on its way, so a slow connection
// shows fewer frames per second instead of falling seconds behind. (The old version
// used an endless MJPEG stream, which piled up ~2 s of delay on a slow link.)

class GGPreview {
  constructor({ blurredImg, rawImg, onInfo }) {
    this.blurredImg = blurredImg;
    this.rawImg = rawImg;
    this.onInfo = onInfo || (() => {});
    this.urls = {};
    this.times = [];
    this._open();
  }

  _open() {
    const ws = new WebSocket(`${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/ws/preview`);
    ws.binaryType = "blob";
    let header = null, parts = [];
    ws.onopen = () => ws.send(this.rawImg ? "next raw" : "next");
    ws.onmessage = (e) => {
      if (typeof e.data === "string") {
        header = JSON.parse(e.data); parts = [];
        if (header.empty) { setTimeout(() => ws.readyState === 1 && ws.send(this.rawImg ? "next raw" : "next"), 300); }
        return;
      }
      parts.push(e.data);
      const expected = header.raw ? 2 : 1;
      if (parts.length < expected) return;
      this._show(this.blurredImg, "blurred", parts[0]);
      if (header.raw) this._show(this.rawImg, "raw", parts[1]);
      this._tick(header);
      ws.send(this.rawImg ? "next raw" : "next");   // ask for the next one only after this one arrived
    };
    ws.onclose = () => setTimeout(() => this._open(), 1000);   // server restarted: reconnect
  }

  _show(img, key, blob) {
    if (!img) return;
    const url = URL.createObjectURL(blob);
    img.src = url;
    if (this.urls[key]) URL.revokeObjectURL(this.urls[key]);
    this.urls[key] = url;
  }

  _tick(header) {
    const now = performance.now();
    this.times.push(now);
    this.times = this.times.filter((t) => now - t < 2000);
    this.onInfo({ fps: this.times.length / 2, ageMs: header.age_ms, status: header.status });
  }
}
