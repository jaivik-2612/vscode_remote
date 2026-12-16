/*
 * FairShare service worker: the whole app is one self-contained document
 * plus its icons, so the strategy is simply precache-then-serve. The cache
 * name carries a content hash stamped at build time; a new build installs
 * into a fresh cache, activation deletes the old ones, and the page picks
 * up the new version on its next load.
 */

const CACHE = 'fairshare-__CACHE_VERSION__';
const ASSETS = [
  './',
  './index.html',
  './manifest.webmanifest',
  './icon-192.png',
  './icon-512.png',
  './apple-touch-icon.png',
  './privacy.html',
  './terms.html',
];

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(CACHE).then((cache) => cache.addAll(ASSETS)).then(() => self.skipWaiting()),
  );
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(
        keys.filter((key) => key.startsWith('fairshare-') && key !== CACHE)
          .map((key) => caches.delete(key)),
      ))
      .then(() => self.clients.claim()),
  );
});

/** Fetch and, if it is one of ours and it worked, keep a copy. */
function fetchAndCache(request) {
  return fetch(request).then((response) => {
    if (response.ok) {
      const copy = response.clone();
      caches.open(CACHE).then((cache) => cache.put(request, copy));
    }
    return response;
  });
}

self.addEventListener('fetch', (event) => {
  const request = event.request;
  if (request.method !== 'GET') return;

  // Anything that is not ours goes to the network untouched. The app fetches
  // price history from TMX and Alpha Vantage, and putting a third party's API
  // behind an asset cache would serve yesterday's prices as today's and
  // swallow the errors that say so. Leaving the request alone also keeps it
  // visible to the page, rather than reissued from this worker's context.
  let url;
  try {
    url = new URL(request.url);
  } catch {
    return; // not a URL this worker can reason about; let the browser have it
  }
  if (url.origin !== location.origin) return;

  event.respondWith(
    caches.match(request).then((hit) => {
      if (hit) return hit;
      // A launch from the installed icon can carry query parameters that no
      // precached entry matches exactly; it still wants the one document this
      // app is made of. Matching on the document rather than ignoring every
      // query string keeps that narrow, so a same-origin data URL with a
      // query is not quietly answered with the page.
      if (request.mode === 'navigate') {
        return caches.match('./index.html').then((doc) => doc ?? fetchAndCache(request));
      }
      return fetchAndCache(request);
    }),
  );
});
