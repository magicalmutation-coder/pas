// modules/games/client/sw.js
//
// The guest Game House is installable: this caches the page shell so the icon
// opens instantly, while every /api/ request goes straight to the host - a table
// state is never served from the cache, because it is the one thing that must be
// current. Card art and icons are cached after the first use.
const VERSION = new URL(self.location.href).searchParams.get('v') || '1';
const CACHE = 'gamehouse-' + VERSION;
const SHELL = [
  '/play/',
  '/assets/theme.css',
  '/assets/embed.js',
  '/assets/nonsense/mischief.svg',
  '/assets/nonsense/items.svg',
  '/assets/nonsense/monsters.svg',
  '/assets/nonsense/events.svg',
  '/assets/nonsense/chaos.svg',
  '/play/icon-192.png',
  '/play/icon-512.png'
];

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(CACHE).then((cache) => cache.addAll(SHELL)).then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', (event) => {
  const url = new URL(event.request.url);
  if (event.request.method !== 'GET') return;
  if (url.pathname.startsWith('/api/')) return; // always live
  if (event.request.mode === 'navigate') {
    // Network first so a new build arrives; the cached shell is the offline fallback.
    event.respondWith(
      fetch(event.request).then((response) => {
        const copy = response.clone();
        caches.open(CACHE).then((cache) => cache.put('/play/', copy));
        return response;
      }).catch(() => caches.match('/play/'))
    );
    return;
  }
  event.respondWith(
    caches.match(event.request).then((hit) => {
      if (hit) return hit;
      return fetch(event.request).then((response) => {
        if (response.ok && (url.pathname.startsWith('/assets/') || url.pathname.startsWith('/play/'))) {
          const copy = response.clone();
          caches.open(CACHE).then((cache) => cache.put(event.request, copy));
        }
        return response;
      });
    })
  );
});
