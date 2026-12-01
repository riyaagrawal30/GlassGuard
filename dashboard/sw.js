// Service worker. Owner: Aryan.
// In plain words: a tiny background script the browser needs before it will offer
// "Install app" / "Add to Home Screen". It keeps a copy of the page files (HTML, CSS, JS,
// icons) so the app opens even on a flaky connection. It NEVER stores video, status or
// anything from /video, /api or /ws: those always go straight to the server.

const CACHE = "glassguard-shell-v2";
const SHELL = ["/", "/relay", "/static/app.css", "/static/dashboard.js", "/static/relay.js",
               "/static/camera.js", "/static/preview.js",
               "/static/register-sw.js", "/manifest.webmanifest", "/static/icons/icon-192.png"];

self.addEventListener("install", (e) => {
  e.waitUntil(caches.open(CACHE).then((c) => c.addAll(SHELL)).then(() => self.skipWaiting()));
});

self.addEventListener("activate", (e) => {
  e.waitUntil(caches.keys().then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
    .then(() => self.clients.claim()));
});

self.addEventListener("fetch", (e) => {
  const url = new URL(e.request.url);
  if (e.request.method !== "GET" || url.origin !== location.origin || !SHELL.includes(url.pathname)) return;
  // Network first, so code changes show up straight away; the cached copy is only a fallback.
  e.respondWith(
    fetch(e.request)
      .then((res) => { const copy = res.clone(); caches.open(CACHE).then((c) => c.put(e.request, copy)); return res; })
      .catch(() => caches.match(e.request))
  );
});
