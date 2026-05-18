const CACHE = 'mindpalace-v31';
// index.html is intentionally excluded — always fetched fresh so remote devices
// never get a stale UI after server-side changes.
const STATIC = ['/manifest.json', '/icon.png', '/home.png'];

self.addEventListener('install', e => {
  e.waitUntil(
    caches.open(CACHE).then(c => c.addAll(STATIC)).then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', e => {
  e.waitUntil(
    caches.keys().then(keys =>
      Promise.all(keys.filter(k => k !== CACHE).map(k => caches.delete(k)))
    ).then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', e => {
  const url = new URL(e.request.url);

  // Always network: API, file content, and the main HTML shell
  if (url.pathname.startsWith('/api/') ||
      url.pathname.startsWith('/files/') ||
      url.pathname === '/' ||
      url.pathname === '/index.html' ||
      url.pathname === '/sw.js') {
    e.respondWith(fetch(e.request).catch(() => caches.match(e.request)));
    return;
  }

  // Truly static assets (icons, manifest, background image): cache-first
  e.respondWith(
    caches.match(e.request).then(cached => {
      if (cached) return cached;
      return fetch(e.request).then(res => {
        if (res.ok) {
          const clone = res.clone();
          caches.open(CACHE).then(c => c.put(e.request, clone));
        }
        return res;
      });
    })
  );
});
