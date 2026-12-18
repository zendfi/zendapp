// Checks, in a real Chrome, what web/zend_sw.js and web/zend_sw_register.js do with ZendID's
// hand finder files: fetched ahead of time, kept across deploys, served with no network, skipped
// on data-saver or 2G, and never stored half-downloaded. Uses the real worker, the real register
// script and the real web/ziro/prefetch.json, with small stand-in files at the listed paths.
//
//   PUPPETEER_CORE=/path/to/node_modules/puppeteer-core node tool/ziro_prefetch_check.js
//   (CHROME=/usr/bin/google-chrome by default)
const fs = require('fs');
const http = require('http');
const os = require('os');
const path = require('path');
const puppeteer = require(process.env.PUPPETEER_CORE || 'puppeteer-core');

const WEB = path.join(__dirname, '..', 'web');
const list = JSON.parse(fs.readFileSync(path.join(WEB, 'ziro', 'prefetch.json'), 'utf8')).urls;
const MODELS = 'zend-ziro-models-v1';
const FILE_BYTES = 300 * 1024;

function stamp(src, build, sw) {
  return src.replace(/__ZEND_BUILD__/g, build).replace(/__ZEND_SW__/g, sw);
}
const swSource = fs.readFileSync(path.join(WEB, 'zend_sw.js'), 'utf8');
let registerSource = fs.readFileSync(path.join(WEB, 'zend_sw_register.js'), 'utf8');
if (!registerSource.includes('var PREFETCH_AFTER_MS = 25000;')) throw new Error('PREFETCH_AFTER_MS line changed; update this check');
registerSource = registerSource.replace('var PREFETCH_AFTER_MS = 25000;', 'var PREFETCH_AFTER_MS = 300;');

// A stand-in site. `dark` makes every request fail like a dead network; `breakAt` cuts one path
// off half way; `sw` is the worker source served right now.
function site(opts = {}) {
  const s = { dark: false, breakAt: null, build: 'build-1', swMode: 'on', hits: {} };
  const body = (u) => (opts.real ? fs.readFileSync(path.join(WEB, u)) : Buffer.alloc(FILE_BYTES, u.length % 251));
  const types = { '.mjs': 'text/javascript', '.js': 'text/javascript', '.wasm': 'application/wasm' };
  s.server = http.createServer((req, res) => {
    const p = new URL(req.url, 'http://x').pathname;
    s.hits[p] = (s.hits[p] || 0) + 1;
    if (s.dark) return req.socket.destroy();
    if (p === '/' || p === '/index.html') {
      res.setHeader('content-type', 'text/html');
      return res.end('<!doctype html><title>t</title><script src="zend_sw_register.js"></script>');
    }
    if (p === '/zend_sw.js') {
      res.setHeader('content-type', 'text/javascript');
      res.setHeader('cache-control', 'no-cache');
      return res.end(stamp(swSource, s.build, s.swMode));
    }
    if (p === '/zend_sw_register.js') {
      res.setHeader('content-type', 'text/javascript');
      return res.end(registerSource);
    }
    if (p === '/ziro/prefetch.json') {
      res.setHeader('content-type', 'application/json');
      return res.end(fs.readFileSync(path.join(WEB, 'ziro', 'prefetch.json')));
    }
    if (opts.real && p === '/ziro/ziro_vision_web.mjs') {
      res.setHeader('content-type', 'text/javascript');
      return res.end(fs.readFileSync(path.join(WEB, p)));
    }
    if (list.includes(p)) {
      const data = body(p);
      res.setHeader('content-type', types[path.extname(p)] || 'application/octet-stream');
      res.setHeader('cache-control', 'public, max-age=31536000, immutable');
      res.setHeader('content-length', data.length);
      if (s.breakAt === p) {
        res.write(data.subarray(0, data.length / 2));
        return setTimeout(() => req.socket.destroy(), 50);
      }
      return res.end(data);
    }
    if (p === '/other.js') return res.end('x');
    res.statusCode = 404;
    res.end('no');
  });
  return new Promise((ok) => s.server.listen(0, '127.0.0.1', () => { s.port = s.server.address().port; ok(s); }));
}

let failed = 0;
function check(name, ok, extra = '') {
  console.log(`${ok ? 'ok  ' : 'FAIL'} ${name}${extra ? '  ' + extra : ''}`);
  if (!ok) failed++;
}
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
async function until(fn, ms = 15000) {
  const end = Date.now() + ms;
  while (Date.now() < end) { if (await fn()) return true; await sleep(150); }
  return false;
}
const stored = (page) => page.evaluate(async (n) => {
  if (!(await caches.keys()).includes(n)) return [];
  return (await (await caches.open(n)).keys()).map((r) => new URL(r.url).pathname);
}, MODELS);
const cacheNames = (page) => page.evaluate(() => caches.keys());

async function open(browser, s, setup) {
  const ctx = await browser.createBrowserContext();
  const page = await ctx.newPage();
  if (setup) await setup(page);
  await page.goto(`http://127.0.0.1:${s.port}/`);
  await page.evaluate(() => navigator.serviceWorker.ready.then(() => true));
  return { ctx, page };
}

(async () => {
  const browser = await puppeteer.launch({
    executablePath: process.env.CHROME || '/usr/bin/google-chrome',
    headless: 'new',
    args: ['--no-sandbox', '--disable-gpu'],
  });
  try {
    // 1. The page fetches the files ahead of time, once each.
    let s = await site();
    let { ctx, page } = await open(browser, s);
    const got = await until(async () => (await stored(page)).length === list.length);
    check('1a all hand finder files are stored ahead of time', got, JSON.stringify(await stored(page)));
    check('1b each was downloaded once', list.every((u) => s.hits[u] === 1), JSON.stringify(list.map((u) => s.hits[u])));

    // 2. With the network gone, they still load; an ordinary uncached file does not.
    s.dark = true;
    const offline = await page.evaluate(async (urls) => {
      const out = {};
      for (const u of urls) {
        try { const r = await fetch(u); out[u] = r.status + ':' + (await r.arrayBuffer()).byteLength; }
        catch (e) { out[u] = 'error'; }
      }
      try { await fetch('/other.js'); out.other = 'loaded'; } catch (e) { out.other = 'error'; }
      return out;
    }, list);
    check('2a files load with no network', list.every((u) => offline[u] === `200:${FILE_BYTES}`), JSON.stringify(offline));
    check('2b an uncached file fails offline (so 2a really came from the cache)', offline.other === 'error');
    s.dark = false;

    // 3. A new deploy (new build id) keeps the model cache and drops the old build's cache.
    const before = (await cacheNames(page)).sort();
    s.build = 'build-2';
    await page.evaluate(() => navigator.serviceWorker.getRegistration().then((r) => r.update()));
    const swapped = await until(async () => {
      const n = await cacheNames(page);
      return n.includes('zend-web-build-2') && !n.includes('zend-web-build-1');
    }, 10000);
    const after = (await cacheNames(page)).sort();
    check('3a the old build cache is gone after a deploy', swapped && !after.includes('zend-web-build-1'), JSON.stringify({ before, after }));
    check('3b the model cache survived the deploy', (await stored(page)).length === list.length, JSON.stringify(await stored(page)));
    const hitsBefore = JSON.stringify(list.map((u) => s.hits[u]));
    s.dark = true;
    const stillThere = await page.evaluate((u) => fetch(u).then((r) => r.status).catch(() => 'error'), list[3]);
    s.dark = false;
    check('3c and still serves offline', stillThere === 200, String(stillThere));

    // 4. The kill switch clears everything, models included.
    s.swMode = 'off';
    // Only update once the previous worker has settled (an update during an install is dropped).
    await until(() => page.evaluate(() => navigator.serviceWorker.getRegistration().then((r) => !r.installing && !r.waiting)), 5000);
    await page.evaluate(() => navigator.serviceWorker.getRegistration().then((r) => r.update()));
    const cleared = await until(async () => (await cacheNames(page)).length === 0, 10000);
    check('4 kill switch (ZEND_WEB_SW=off) empties every cache', cleared, JSON.stringify(await cacheNames(page)));
    await ctx.close();
    s.server.close();

    // 5. Data-saver and 2G fetch nothing.
    for (const [label, conn] of [['data saver', { saveData: true, effectiveType: '4g' }], ['2g', { saveData: false, effectiveType: '2g' }]]) {
      s = await site();
      ({ ctx, page } = await open(browser, s, (p) => p.evaluateOnNewDocument((c) => {
        Object.defineProperty(navigator, 'connection', { value: c, configurable: true });
      }, conn)));
      await sleep(2500);
      check(`5 ${label}: nothing is fetched`, (await stored(page)).length === 0 && list.every((u) => !s.hits[u]), JSON.stringify(s.hits));
      await ctx.close();
      s.server.close();
    }

    // 7. The real files: the real loader (ziro_vision_web.mjs) starts the real hand finder with
    // the server switched off, so every file it needs must come from the stored copies.
    if (list.every((u) => fs.existsSync(path.join(WEB, u)))) {
      s = await site({ real: true });
      ({ ctx, page } = await open(browser, s));
      const full = await until(async () => (await stored(page)).length === list.length, 30000);
      check('7a the real files are stored ahead of time', full);
      await page.evaluate(() => import('/ziro/ziro_vision_web.mjs').then((m) => { window.__vision = m; }));
      s.dark = true;
      const t0 = Date.now();
      const started = await page.evaluate(() => window.__vision.prepare().then(() => 'ready', (e) => 'failed: ' + (e && e.message || e)));
      check('7b the hand finder starts with no network (from the stored files)', started === 'ready', `${started} in ${Date.now() - t0} ms`);
      s.dark = false;
      const big = list.filter((u) => /\.(wasm|task)$/.test(u));
      check('7c the big files were downloaded once, not again for the loader', big.every((u) => s.hits[u] === 1), JSON.stringify(big.map((u) => s.hits[u])));
      await ctx.close();
      s.server.close();
    } else {
      console.log('skip 7: the real files aren\'t here (run tool/fetch_ziro_assets.sh web first)');
    }

    // 6. A download cut off half way is not stored; the next visit completes it.
    s = await site();
    s.breakAt = list[2];
    ({ ctx, page } = await open(browser, s));
    await until(async () => (await stored(page)).length >= list.length - 1, 8000);
    await sleep(1000);
    let have = await stored(page);
    check('6a the cut-off file is not stored, the others are', !have.includes(list[2]) && have.length === list.length - 1, JSON.stringify(have));
    s.breakAt = null;
    await page.reload();
    await page.evaluate(() => navigator.serviceWorker.ready.then(() => true));
    const healed = await until(async () => (await stored(page)).length === list.length, 10000);
    check('6b the next visit completes it', healed, JSON.stringify(await stored(page)));
    check('6c files already stored are not downloaded again', list.filter((u) => u !== list[2]).every((u) => s.hits[u] === 1), JSON.stringify(list.map((u) => s.hits[u])));
    await ctx.close();
    s.server.close();
  } finally {
    await browser.close();
  }
  console.log(failed ? `\n${failed} check(s) failed` : '\nall checks passed');
  process.exit(failed ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(2); });
