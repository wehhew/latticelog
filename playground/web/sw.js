// Zero-CDN first-party Service Worker for the latticelog Offline Playground PWA.
// Strictly caches only same-origin playground assets under strict CSP (`default-src 'self'`).

const CACHE_NAME = 'latticelog-playground-v0.3.0';

// Required app-shell assets; install fails cleanly if any required asset cannot be cached
// so an active offline cache is never wiped by a broken install.
const CORE_PRECACHE_ASSETS = [
  './',
  './index.html',
  './styles.css',
  './app.js',
  './runtime.js',
  './worker.js',
  './share.js',
  './export.js',
  './dag.js',
  './editor.js',
  './i18n.js',
  './samples.js',
  './manifest.webmanifest',
  './icon.svg',
  './dist/latticelog_playground.js',
];

// Best-effort secondary assets (e.g. Wasm-GC binary on JS-only builds, optional stress sample).
const OPTIONAL_PRECACHE_ASSETS = [
  './dist/latticelog_playground.wasm',
  './samples/npm-lock-520pkgs.json',
  './og-card.png',
];

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches
      .open(CACHE_NAME)
      .then(async (cache) => {
        await cache.addAll(CORE_PRECACHE_ASSETS.map((asset) => new Request(asset, { cache: 'reload' })));
        await Promise.all(
          OPTIONAL_PRECACHE_ASSETS.map((asset) =>
            cache.add(new Request(asset, { cache: 'reload' })).catch(() => undefined),
          ),
        );
      })
      .then(() => self.skipWaiting()),
  );
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((keys) =>
        Promise.all(
          keys
            .filter((key) => key.startsWith('latticelog-playground-') && key !== CACHE_NAME)
            .map((key) => caches.delete(key)),
        ),
      )
      .then(() => self.clients.claim()),
  );
});

self.addEventListener('fetch', (event) => {
  const { request } = event;
  if (request.method !== 'GET') return;

  let url;
  try {
    url = new URL(request.url);
  } catch {
    return;
  }

  // Strictly first-party same-origin scope only; never proxy external origins.
  if (url.origin !== self.location.origin) return;
  const scopeUrl = new URL(self.registration.scope);
  if (!url.pathname.startsWith(scopeUrl.pathname)) return;

  if (request.mode === 'navigate') {
    const isShellNav =
      url.pathname === scopeUrl.pathname || url.pathname === `${scopeUrl.pathname}index.html`;
    event.respondWith(
      fetch(request)
        .then(async (resp) => {
          const contentType = (resp.headers.get('content-type') || '').toLowerCase();
          if (
            isShellNav &&
            resp &&
            resp.ok &&
            resp.type === 'basic' &&
            !resp.redirected &&
            contentType.includes('text/html')
          ) {
            const cache = await caches.open(CACHE_NAME);
            await cache.put('./index.html', resp.clone()).catch(() => {});
          }
          return resp;
        })
        .catch(async () => {
          const cache = await caches.open(CACHE_NAME);
          const hit =
            (await cache.match('./index.html', { ignoreSearch: true })) ||
            (await cache.match('./', { ignoreSearch: true }));
          return (
            hit ||
            new Response('Offline resource unavailable', {
              status: 503,
              statusText: 'Service Unavailable',
              headers: { 'Content-Type': 'text/plain; charset=utf-8' },
            })
          );
        }),
    );
    return;
  }

  let resolveRevalidate;
  const revalidateDone = new Promise((resolve) => {
    resolveRevalidate = resolve;
  });
  event.waitUntil(revalidateDone);

  event.respondWith(
    (async () => {
      try {
        const cache = await caches.open(CACHE_NAME);
        const cached = await cache.match(request, { ignoreSearch: true });
        const networkPromise = fetch(request)
          .then(async (resp) => {
            if (resp && resp.ok && resp.type === 'basic' && !resp.redirected) {
              await cache.put(request, resp.clone()).catch(() => {});
            }
            return resp;
          })
          .catch(() => null);

        if (cached) {
          networkPromise.finally(resolveRevalidate);
          return cached;
        }
        const live = await networkPromise;
        resolveRevalidate();
        if (live) return live;
        return new Response('Offline resource unavailable', {
          status: 503,
          statusText: 'Service Unavailable',
          headers: { 'Content-Type': 'text/plain; charset=utf-8' },
        });
      } catch {
        resolveRevalidate();
        return new Response('Offline resource unavailable', {
          status: 503,
          statusText: 'Service Unavailable',
          headers: { 'Content-Type': 'text/plain; charset=utf-8' },
        });
      }
    })(),
  );
});
