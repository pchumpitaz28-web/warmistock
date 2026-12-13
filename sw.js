/* Service worker de WarmiStock: permite instalar la app y abrirla rápido.
   Solo guarda la "carcasa" de la aplicación; los datos siempre vienen de Supabase (nunca se guardan en caché). */
const CACHE = 'warmistock-v2';
const SHELL = ['./', './index.html', './vendor/supabase.js', './manifest.webmanifest', './icons/icon-192.png', './icons/icon-512.png'];

self.addEventListener('install', e => { e.waitUntil(caches.open(CACHE).then(c => c.addAll(SHELL)).then(() => self.skipWaiting())); });
self.addEventListener('activate', e => {
  e.waitUntil(caches.keys().then(ks => Promise.all(ks.filter(k => k !== CACHE).map(k => caches.delete(k)))).then(() => self.clients.claim()));
});
self.addEventListener('fetch', e => {
  const url = new URL(e.request.url);
  if (e.request.method !== 'GET' || url.origin !== self.location.origin) return;        // Supabase y fuentes: directo a la red
  if (url.pathname.endsWith('/config.js') || url.pathname.startsWith('/api/') || url.pathname === '/health') return;
  // Red primero (siempre la versión más nueva); si no hay conexión, se usa la copia guardada
  e.respondWith(fetch(e.request).then(r => {
    if (r.ok) { const copy = r.clone(); caches.open(CACHE).then(c => c.put(e.request, copy)); }
    return r;
  }).catch(() => caches.match(e.request).then(r => r || caches.match('./index.html'))));
});
