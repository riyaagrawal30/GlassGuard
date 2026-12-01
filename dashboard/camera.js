// Shared camera sender, used by the relay page AND the dashboard. Owner: Aryan.
//
// In plain words: open the camera, and several times a second take a snapshot,
// squeeze it into a JPEG, and send it to the server over a WebSocket. If the
// WebSocket cannot connect (some iPhones refuse it with a self-made certificate),
// fall back to plain HTTP POSTs to /api/ingest. Nothing is saved anywhere.
//
// Why there is a "page hidden" warning: browsers slow a background tab down to about
// one timer tick per second. A camera page in a background tab therefore sends
// ~1 frame per second, which looks like terrible lag. Keep the page sending in
// front, or use the camera button on the dashboard itself.

class GGCamera {
  constructor({ video, onStatus, onFps }) {
    this.video = video;
    this.canvas = document.createElement("canvas");
    this.ctx = this.canvas.getContext("2d");
    this.onStatus = onStatus || (() => {});
    this.onFps = onFps || (() => {});
    this.running = false;
    this.inFlight = 0;
    this.sent = [];
    this.MAX_IN_FLIGHT = 2;   // never queue up frames on a slow network; send fresh ones instead
    document.addEventListener("visibilitychange", () => {
      if (this.running && document.hidden) this.onStatus("Paused: this page is in the background. Keep it in front while sending.", "warn");
      else if (this.running) this.onStatus("Sending to GlassGuard.", "good");
    });
  }

  async start({ facing = "environment", short = 720, fps = 15 } = {}) {
    if (!navigator.mediaDevices?.getUserMedia) {
      this.onStatus("This page needs HTTPS to use the camera. Start the server with --lan and open the https:// address.", "bad");
      return false;
    }
    try {
      this.stream = await navigator.mediaDevices.getUserMedia({
        audio: false,
        video: { facingMode: facing, height: { ideal: short }, width: { ideal: Math.round(short * 16 / 9) }, frameRate: { ideal: fps } },
      });
    } catch (err) {
      this.onStatus(`Camera blocked: ${err.message}. Allow camera access for this site and try again.`, "bad");
      return false;
    }
    this.short = short;
    this.video.srcObject = this.stream;
    await this.video.play();
    this.running = true;
    try { this.wakeLock = await navigator.wakeLock?.request("screen"); } catch {}
    await this._connect();
    this.timer = setInterval(() => this._sendFrame(), 1000 / fps);
    return true;
  }

  stop() {
    this.running = false;
    clearInterval(this.timer);
    this.ws?.close(); this.ws = null; this.mode = null; this.inFlight = 0;
    this.stream?.getTracks().forEach((t) => t.stop()); this.stream = null;
    this.video.srcObject = null;
    this.wakeLock?.release?.(); this.wakeLock = null;
    this.onFps(0);
    this.onStatus("Stopped. Viewers see a blurred hold frame until you start again.", "");
  }

  _connect() {
    return new Promise((resolve) => {
      const url = `${location.protocol === "https:" ? "wss" : "ws"}://${location.host}/ws/ingest`;
      let settled = false;
      const useHttp = () => {
        if (settled) return; settled = true;
        this.mode = "http"; this.onStatus("Sending over HTTP (WebSocket was refused).", "good"); resolve();
      };
      try { this.ws = new WebSocket(url); } catch { return useHttp(); }
      this.ws.binaryType = "arraybuffer";
      const giveUp = setTimeout(useHttp, 3000);
      this.ws.onopen = () => {
        clearTimeout(giveUp); settled = true; this.mode = "ws";
        this.onStatus("Sending to GlassGuard.", "good"); resolve();
      };
      this.ws.onmessage = () => { this.inFlight = Math.max(0, this.inFlight - 1); };   // server says "ok" per frame
      this.ws.onerror = () => { clearTimeout(giveUp); useHttp(); };
      this.ws.onclose = () => {
        if (this.running && this.mode === "ws") {
          this.onStatus("Connection lost, reconnecting…", "warn");
          this.inFlight = 0; setTimeout(() => this.running && this._connect(), 1000);
        }
      };
    });
  }

  _sendFrame() {
    if (!this.running || this.inFlight >= this.MAX_IN_FLIGHT || !this.video.videoWidth) return;
    const vw = this.video.videoWidth, vh = this.video.videoHeight;
    const scale = Math.min(1, this.short / Math.min(vw, vh));
    this.canvas.width = Math.round(vw * scale); this.canvas.height = Math.round(vh * scale);
    this.ctx.drawImage(this.video, 0, 0, this.canvas.width, this.canvas.height);
    this.inFlight++;
    this.canvas.toBlob(async (blob) => {
      if (!blob || !this.running) { this.inFlight--; return; }
      try {
        if (this.mode === "ws" && this.ws?.readyState === WebSocket.OPEN) {
          this.ws.send(await blob.arrayBuffer());
        } else if (this.mode === "http") {
          await fetch("/api/ingest", { method: "POST", body: blob, headers: { "Content-Type": "image/jpeg" } });
          this.inFlight--;
        } else { this.inFlight--; return; }
        this._countSent();
      } catch { this.inFlight = Math.max(0, this.inFlight - 1); }
    }, "image/jpeg", 0.7);
  }

  _countSent() {
    const now = performance.now();
    this.sent.push(now);
    this.sent = this.sent.filter((t) => now - t < 2000);
    this.onFps(this.sent.length / 2);
  }
}
