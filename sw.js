/* Service worker de la app de carga: deja guardada la app en el teléfono para que abra sin señal.
   - La página (index.html) se pide primero a la red, así siempre llega la versión nueva;
     si no hay señal, se usa la guardada.
   - La librería de Supabase, el logo y las fuentes se sirven desde lo guardado y se renuevan de fondo.
   - Las consultas a la base de datos NO pasan por acá: de eso se ocupa la cola de la app. */
const VERSION = 'hdm-app-v2';
const PROPIOS = ['./', 'index.html', 'enfermeria-def.js', 'logo.png', 'icon-192.png', 'icon-512.png', 'apple-touch-icon.png', 'manifest.json'];
const EXTERNOS = ['https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2'];

self.addEventListener('install', e => {
  e.waitUntil((async () => {
    const c = await caches.open(VERSION);
    await Promise.all(PROPIOS.map(u => c.add(u).catch(() => {})));
    await Promise.all(EXTERNOS.map(async u => {
      try { c.put(u, await fetch(u, { mode:'cors' })); } catch(_) {}
    }));
    self.skipWaiting();
  })());
});

self.addEventListener('activate', e => {
  e.waitUntil((async () => {
    for(const k of await caches.keys()) if(k !== VERSION) await caches.delete(k);
    await self.clients.claim();
  })());
});

const esPaginaDeCarga = url => url.origin === self.location.origin &&
  (url.pathname.endsWith('/') || url.pathname.endsWith('/index.html'));

self.addEventListener('fetch', e => {
  const req = e.request;
  if(req.method !== 'GET') return;
  const url = new URL(req.url);

  // La página: primero la red, si no hay, lo guardado.
  if(req.mode === 'navigate' ? esPaginaDeCarga(url) : (url.origin === self.location.origin && url.pathname.endsWith('/index.html'))){
    e.respondWith((async () => {
      const c = await caches.open(VERSION);
      try {
        const r = await fetch(req);
        if(r.ok) c.put('index.html', r.clone());
        return r;
      } catch(_) {
        return (await c.match('index.html')) || (await c.match('./')) || Response.error();
      }
    })());
    return;
  }

  // Las preguntas de enfermería van junto con la página: primero la red, si no hay, lo guardado.
  if(url.origin === self.location.origin && url.pathname.endsWith('/enfermeria-def.js')){
    e.respondWith((async () => {
      const c = await caches.open(VERSION);
      try { const r = await fetch(req); if(r.ok) c.put('enfermeria-def.js', r.clone()); return r; }
      catch(_) { return (await c.match('enfermeria-def.js')) || Response.error(); }
    })());
    return;
  }

  // Recursos que cambian poco: lo guardado al instante y se renueva de fondo.
  const propio = url.origin === self.location.origin && PROPIOS.some(p => p !== './' && url.pathname.endsWith('/' + p));
  const externo = url.hostname === 'cdn.jsdelivr.net' && url.pathname.includes('@supabase/supabase-js')
               || url.hostname === 'fonts.googleapis.com' || url.hostname === 'fonts.gstatic.com';
  if(!propio && !externo) return;
  e.respondWith((async () => {
    const c = await caches.open(VERSION);
    const guardado = await c.match(req, { ignoreSearch: propio });
    const red = fetch(req).then(r => { if(r.ok || r.type === 'opaque') c.put(req, r.clone()); return r; }).catch(() => null);
    return guardado || (await red) || Response.error();
  })());
});
