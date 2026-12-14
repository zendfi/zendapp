// Reproduces the web liveness iframe (liveness_page_web.dart): a parent origin like
// app.usezend.app with a Permissions-Policy header, embedding a child origin like the liveness
// page. The page prints what the browser says about the camera on both sides.
//
//   node tool/liveness_iframe_check.js &
//   google-chrome --headless=new --use-fake-ui-for-media-stream --use-fake-device-for-media-stream \
//     --virtual-time-budget=5000 --dump-dom 'http://127.0.0.1:8701/?policy=old'
//
// policy=live (today's vercel.json), old (camera=(self), before 2026-12-06), none (no header).
const http = require('http');
const PARENT = 8701, CHILD = 8702;
const childOrigin = `http://127.0.0.1:${CHILD}`;
const policies = {
  live: `camera=(self "${childOrigin}"), microphone=(), geolocation=(), payment=()`,
  old: 'camera=(self), microphone=(), geolocation=(), payment=()',
  none: null,
};

const child = `<!doctype html><script>
(async () => {
  const out = {};
  const pp = document.permissionsPolicy || document.featurePolicy;
  out.allows = pp ? pp.allowsFeature('camera') : 'unknown';
  try { out.state = (await navigator.permissions.query({ name: 'camera' })).state; } catch (e) { out.state = e.name; }
  parent.postMessage(JSON.stringify(out), '*');  // before getUserMedia, which can hang headless
  try { const s = await navigator.mediaDevices.getUserMedia({ video: true }); out.gum = 'ok'; s.getTracks().forEach(t => t.stop()); }
  catch (e) { out.gum = e.name + ': ' + e.message; }
  parent.postMessage(JSON.stringify(out), '*');
})();
</script>`;

const parentPage = `<!doctype html><body><pre id=r>pending</pre><script>
const f = document.createElement('iframe');
f.allow = 'camera'; f.src = '${childOrigin}/#x';
let frameAllows = 'n/a';
f.addEventListener('load', () => { frameAllows = f.featurePolicy ? f.featurePolicy.allowsFeature('camera') : 'n/a'; });
window.addEventListener('message', e => {
  document.getElementById('r').textContent = JSON.stringify({ frameAllows, child: JSON.parse(e.data) });
});
document.body.appendChild(f);
</script></body>`;

http.createServer((req, res) => {
  const p = policies[new URL(req.url, 'http://x').searchParams.get('policy') || 'live'];
  const h = { 'content-type': 'text/html' };
  if (p) h['permissions-policy'] = p;
  res.writeHead(200, h);
  res.end(parentPage);
}).listen(PARENT, '127.0.0.1');
http.createServer((req, res) => { res.writeHead(200, { 'content-type': 'text/html' }); res.end(child); }).listen(CHILD, '127.0.0.1');
console.log('ready on', PARENT, CHILD);
