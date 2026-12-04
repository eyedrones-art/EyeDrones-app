// Eyedrones — service worker: rende l'app installabile e la fa aprire anche con poca rete.
// Regole semplici per non mostrare mai una versione vecchia:
// - pagine: prima la rete, la copia salvata solo se si è offline
// - file in /assets/ (hanno un nome nuovo a ogni versione): prima la copia salvata
// - tutto ciò che non è di questo sito (Supabase, meteo, mappe...) non passa di qui
const CACHE = "eyedrones-v1";
const BASE = ["/", "/favicon.svg", "/icon-192.png", "/icon-512.png", "/apple-touch-icon.png", "/manifest.webmanifest"];

self.addEventListener("install", (event) => {
  event.waitUntil(caches.open(CACHE).then((c) => c.addAll(BASE)).then(() => self.skipWaiting()));
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys()
      .then((chiavi) => Promise.all(chiavi.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener("fetch", (event) => {
  const req = event.request;
  if (req.method !== "GET") return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return;
  if (url.pathname.startsWith("/.netlify/")) return;
  // le pagine partner, «per-…» e il simulatore sono a parte: non vanno salvate al posto dell'app
  if (url.pathname.startsWith("/partner-") || url.pathname.startsWith("/diventa-partner") || url.pathname.startsWith("/simulatore") || url.pathname.startsWith("/quiz-a1-a3") || url.pathname.startsWith("/per-") || url.pathname.startsWith("/solare") || url.pathname.startsWith("/tetti") || url.pathname.startsWith("/ponte") || url.pathname.startsWith("/ufficio")) return;

  if (req.mode === "navigate") {
    event.respondWith(
      fetch(req)
        .then((res) => {
          const copia = res.clone();
          caches.open(CACHE).then((c) => c.put("/", copia));
          return res;
        })
        .catch(() => caches.match("/"))
    );
    return;
  }

  if (url.pathname.startsWith("/assets/")) {
    event.respondWith(
      caches.match(req).then((salvata) => salvata || fetch(req).then((res) => {
        if (res.ok) { const copia = res.clone(); caches.open(CACHE).then((c) => c.put(req, copia)); }
        return res;
      }))
    );
    return;
  }

  event.respondWith(fetch(req).catch(() => caches.match(req)));
});

// notifiche sul telefono: nuove richieste in zona, «sei stato scelto», annullamenti... (le manda avviso-lavori)
self.addEventListener("push", (event) => {
  let m = {};
  try { m = event.data ? event.data.json() : {}; } catch (e) { m = {}; }
  const url = typeof m.url === "string" && m.url.startsWith(self.location.origin) ? m.url : "/?vai=richieste";
  event.waitUntil(self.registration.showNotification(m.titolo || "EyeDrones", {
    body: m.testo || "Hai un aggiornamento su EyeDrones",
    icon: "/icon-192.png",
    badge: "/badge-96.png",
    tag: "eyedrones-" + url,
    renotify: true,
    vibrate: [180, 80, 180],
    data: { url },
  }));
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  const url = (event.notification.data && event.notification.data.url) || "/?vai=richieste";
  event.waitUntil((async () => {
    const finestre = await self.clients.matchAll({ type: "window", includeUncontrolled: true });
    for (const f of finestre) {
      if (new URL(f.url).origin === self.location.origin && "navigate" in f) { await f.focus(); return f.navigate(url); }
    }
    return self.clients.openWindow(url);
  })());
});
