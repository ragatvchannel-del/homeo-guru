// Homeo Guru — offline helper. Always tries the network first, so updates
// arrive as soon as they are pushed; the saved copy is used only when offline.
const CACHE = "hg-app-v3";
const CORE = ["/app/", "/app/manifest.webmanifest?v=2", "/app/icons/icon-192.png?v=2", "/app/icons/icon-512.png?v=2", "/app/icons/maskable-512.png?v=2", "/config.js"];
self.addEventListener("install", e => { e.waitUntil(caches.open(CACHE).then(c => c.addAll(CORE)).catch(() => {})); self.skipWaiting(); });
self.addEventListener("activate", e => { e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k))))); self.clients.claim(); });
self.addEventListener("fetch", e => {
  const r = e.request, u = new URL(r.url);
  const lib = u.hostname === "cdn.jsdelivr.net"; // the Supabase library the app loads
  if (r.method !== "GET" || (u.origin !== location.origin && !lib) || u.pathname === "/version.json") return; // logins, database and update checks go straight to the network
  e.respondWith(fetch(r).then(res => { if (res.ok || (lib && res.type === "opaque")) { const copy = res.clone(); caches.open(CACHE).then(c => c.put(r, copy)); } return res; })
    .catch(() => caches.match(r).then(m => m || (r.mode === "navigate" ? caches.match("/app/") : Response.error()))));
});
