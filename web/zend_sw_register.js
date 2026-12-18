// Registers Zend's offline cache (zend_sw.js). A separate file because the CSP doesn't allow
// inline scripts. After Flutter has loaded its engine and fonts, it tells the worker which files
// this page used, so the next visit with no signal can open.
//
// It also gets ZendID's hand finder (about 10 MB compressed) onto this browser ahead of time, for
// everyone: the wait people notice is the one when they set up ZendID, so the files are fetched
// quietly beforehand and kept for good (see zend_sw.js). Only once the page has been open a
// while and the browser is idle, so it never competes with the first screens, and not on
// data-saver or a very slow connection. The list is ziro/prefetch.json.
// (It doesn't ask the browser for "persistent storage": Firefox turns that into a prompt.)
(function () {
  if (!('serviceWorker' in navigator)) return;

  var PREFETCH_AFTER_MS = 25000;

  function worthFetching() {
    var c = navigator.connection;
    if (c && (c.saveData || c.effectiveType === 'slow-2g' || c.effectiveType === '2g')) return Promise.resolve(false);
    if (!navigator.storage || !navigator.storage.estimate) return Promise.resolve(true);
    // Leave room: skip when this browser has under 300 MB of its own quota left.
    return navigator.storage.estimate().then(function (e) {
      return !e.quota || e.quota - (e.usage || 0) > 300 * 1024 * 1024;
    }).catch(function () { return true; });
  }

  function prefetchZiro(reg) {
    if (!reg.active) return;
    worthFetching().then(function (ok) {
      if (!ok) return;
      return fetch('ziro/prefetch.json', { cache: 'no-cache' }).then(function (r) {
        return r.ok ? r.json() : null;
      }).then(function (list) {
        if (!list || !Array.isArray(list.urls)) return;
        reg.active.postMessage({ type: 'zend-prefetch-ziro', urls: list.urls });
      });
    }).catch(function () {});
  }

  window.addEventListener('load', function () {
    navigator.serviceWorker.register('zend_sw.js').then(function () {
      return navigator.serviceWorker.ready;
    }).then(function (reg) {
      setTimeout(function () {
        if (!reg.active || !window.performance || !performance.getEntriesByType) return;
        var urls = performance.getEntriesByType('resource')
          .map(function (e) { return e.name; })
          .filter(function (u) { return u.indexOf(location.origin + '/') === 0; });
        reg.active.postMessage({ type: 'zend-cache-urls', urls: urls });
      }, 15000);
      setTimeout(function () {
        if ('requestIdleCallback' in window) requestIdleCallback(function () { prefetchZiro(reg); }, { timeout: 10000 });
        else prefetchZiro(reg);
      }, PREFETCH_AFTER_MS);
    }).catch(function () {});
  });
})();
