// Mode hors ligne : réseau d'abord, cache en secours. Les tuiles de carte ne sont pas mises en cache.
// Les fichiers de l'appli sont redemandés au serveur à chaque fois (cache:'no-cache'), pour qu'une mise à jour arrive tout de suite.
const CACHE = 'vigie-route-v3';
self.addEventListener('install', e => {
  e.waitUntil(caches.open(CACHE).then(c => c.addAll(['./', 'index.html', 'traces.js', 'manifest.json', 'icon.svg'])).then(() => self.skipWaiting()));
});
self.addEventListener('activate', e => e.waitUntil(
  caches.keys().then(noms => Promise.all(noms.filter(n => n !== CACHE).map(n => caches.delete(n)))).then(() => self.clients.claim())
));
self.addEventListener('fetch', e => {
  if (e.request.method !== 'GET') return;
  const u = new URL(e.request.url);
  const local = u.origin === location.origin;
  if (!local && u.hostname !== 'unpkg.com') return;
  if (local && u.pathname.endsWith('version.json')) return;   // toujours en direct, jamais depuis le cache
  e.respondWith(
    fetch(e.request, local ? { cache: 'no-cache' } : {}).then(r => {
      const copie = r.clone();
      caches.open(CACHE).then(c => c.put(e.request, copie));
      return r;
    }).catch(() => caches.match(e.request))
  );
});
