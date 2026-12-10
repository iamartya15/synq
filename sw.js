/* SynQ service worker — deliberately minimal.
   Its jobs: make SynQ installable (PWA) and route notification taps
   (Reply / Mark as read / Mute) back into the app. It does NOT cache the
   app shell or any API traffic, so a new deploy is always live on the
   next load — no stale-version risk. Only the static icons and the
   manifest are cached, cache-first. */
const CACHE = 'synq-static-v1';
const STATIC = ['/icon-192.png', '/icon-512.png', '/manifest.webmanifest'];

self.addEventListener('install', (e) => {
  e.waitUntil(
    caches.open(CACHE).then((c) => c.addAll(STATIC)).then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', (e) => {
  e.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', (e) => {
  if (e.request.method !== 'GET') return;
  const url = new URL(e.request.url);
  if (url.origin !== self.location.origin) return; /* Supabase/CDN: untouched */
  if (STATIC.includes(url.pathname)) {
    e.respondWith(caches.match(e.request).then((hit) => hit || fetch(e.request)));
  }
  /* Everything else goes straight to the network (no respondWith). */
});

self.addEventListener('notificationclick', (e) => {
  e.notification.close();
  const convId = e.notification.data && e.notification.data.convId;
  const action = e.action || '';
  e.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then(async (wins) => {
      const win = wins.find((w) => 'focus' in w);
      /* Mark as read / Mute: apply quietly, do not yank the user into the app. */
      if (convId && (action === 'mark_read' || action === 'mute')) {
        if (win) {
          win.postMessage({ type: 'NOTIF_ACTION', action, convId });
          return;
        }
        return self.clients.openWindow('/?chat=' + encodeURIComponent(convId) + '&action=' + action);
      }
      /* Reply button or plain tap: jump into the chat, composer focused. */
      if (win) {
        await win.focus();
        if (convId) win.postMessage({ type: 'OPEN_CHAT', convId, focus: true });
        return;
      }
      return self.clients.openWindow(convId ? '/?chat=' + encodeURIComponent(convId) + '&focus=1' : '/');
    })
  );
});
