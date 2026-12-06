// Service worker do site dos coroinhas (aplicativo instalável).
// - A página (index.html) vem sempre da internet primeiro; a cópia guardada só
//   é usada sem conexão. Assim, toda atualização do site aparece na hora.
// - Bibliotecas e fontes de fora (jsPDF, Google Fonts) ficam guardadas para abrir rápido.
// - O banco (Supabase) nunca passa pelo cache: os dados são sempre os atuais.

const CACHE = 'coroinhas-v1';
const BASICOS = ['./', './manifest.webmanifest', './icon-192.png', './icon-512.png', './apple-touch-icon.png'];

self.addEventListener('install', ev => {
  ev.waitUntil(caches.open(CACHE).then(c => c.addAll(BASICOS)).catch(() => {}));
  self.skipWaiting();
});

self.addEventListener('activate', ev => {
  ev.waitUntil(
    caches.keys()
      .then(nomes => Promise.all(nomes.filter(n => n !== CACHE).map(n => caches.delete(n))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', ev => {
  const req = ev.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.hostname.endsWith('supabase.co')) return; // dados: sempre da rede

  if (url.origin === self.location.origin) {
    // Arquivos do site: rede primeiro, cópia guardada se estiver sem internet
    ev.respondWith(
      fetch(req)
        .then(resp => {
          if (resp.ok) { const copia = resp.clone(); caches.open(CACHE).then(c => c.put(req, copia)); }
          return resp;
        })
        .catch(() => caches.match(req).then(r => r || caches.match('./')))
    );
    return;
  }

  // Bibliotecas e fontes de fora: usa a cópia guardada e atualiza por trás
  ev.respondWith(
    caches.match(req).then(guardada => {
      const daRede = fetch(req).then(resp => {
        if (resp.ok || resp.type === 'opaque') { const copia = resp.clone(); caches.open(CACHE).then(c => c.put(req, copia)); }
        return resp;
      }).catch(() => guardada);
      return guardada || daRede;
    })
  );
});
