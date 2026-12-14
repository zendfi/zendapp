// Ziro palm capture for the web (app.usezend.app): camera, MediaPipe hand landmarks and a
// browser device key. The palm math (quality gate, crop, CLAHE, template) runs in Dart
// (packages/ziro_vision/lib/src/capture_engine.dart) so it is the same code as the reference
// the phones follow. Everything here is same-origin: the CSP only allows 'self'.
//
// Web tills can't prove their camera is genuine, so the enclave asks for the customer's PIN
// on every payment they take.

// Versioned paths (tool/fetch_ziro_assets.sh): cached for a year, a new version is a new path.
import { FilesetResolver, HandLandmarker } from './vendor/tasks-vision-1.2.3/vision_bundle.mjs';

const BASE = new URL('.', import.meta.url).href;
const MAX_SIDE = 640;

let landmarker = null;
let video = null;
let stream = null;
let streamFacing = null; // what the open camera really is
let streamWant = null;   // what was asked for it
let canvas = null;
let ctx = null;
let lastTs = 0;
let roiCanvas = null;
let roiCtx = null;

/**
 * The palm region at the camera's full resolution, mirrored like the analysis frame: the crop
 * is cut from this, so a palm keeps its crease detail (the 640 px analysis frame left it ~100 px
 * wide). Coordinates: full-resolution pixels of the mirrored frame.
 */
function palmRegion(hand) {
  const W = video.videoWidth, H = video.videoHeight;
  const p = (i) => [hand[i].x, hand[i].y];
  const [p0, p5, p9, p17] = [p(0), p(5), p(9), p(17)];
  // The app's palm quad (stub_reference.dart palmQuad), in normalised coordinates.
  const q = [p5, p17, [p0[0] + 0.8 * (p17[0] - p9[0]), p0[1] + 0.8 * (p17[1] - p9[1])], [p0[0] + 0.8 * (p5[0] - p9[0]), p0[1] + 0.8 * (p5[1] - p9[1])]];
  const xs = q.map((v) => v[0]), ys = q.map((v) => v[1]);
  const mx = 0.08 * (Math.max(...xs) - Math.min(...xs)), my = 0.08 * (Math.max(...ys) - Math.min(...ys));
  const x0 = Math.max(0, Math.floor((Math.min(...xs) - mx) * W)), y0 = Math.max(0, Math.floor((Math.min(...ys) - my) * H));
  const x1 = Math.min(W, Math.ceil((Math.max(...xs) + mx) * W)), y1 = Math.min(H, Math.ceil((Math.max(...ys) + my) * H));
  const rw = x1 - x0, rh = y1 - y0;
  if (rw < 8 || rh < 8 || rw * rh > W * H) return null;
  if (!roiCanvas || roiCanvas.width !== rw || roiCanvas.height !== rh) {
    roiCanvas = typeof OffscreenCanvas !== 'undefined' ? new OffscreenCanvas(rw, rh) : Object.assign(document.createElement('canvas'), { width: rw, height: rh });
    roiCtx = roiCanvas.getContext('2d', { willReadFrequently: true });
  }
  // Mirrored region [x0, x1) is the original [W - x1, W - x0), drawn flipped.
  roiCtx.setTransform(-1, 0, 0, 1, rw, 0);
  roiCtx.drawImage(video, W - x1, y0, rw, rh, 0, 0, rw, rh);
  roiCtx.setTransform(1, 0, 0, 1, 0, 0);
  return { rgba: roiCtx.getImageData(0, 0, rw, rh).data, x: x0, y: y0, w: rw, h: rh, fullW: W, fullH: H };
}

let preparing = null;

export function prepare() {
  if (landmarker) return Promise.resolve(true);
  // Concurrent callers share one load (two loads meant two models on the GPU).
  preparing ??= (async () => {
    const fileset = await FilesetResolver.forVisionTasks(BASE + 'vendor/tasks-vision-1.2.3/wasm');
    const make = (delegate) =>
      HandLandmarker.createFromOptions(fileset, {
        baseOptions: { modelAssetPath: BASE + 'vendor/hand_landmarker-fbc2a30080c3.task', delegate },
        runningMode: 'VIDEO',
        numHands: 1,
      });
    try {
      landmarker = await make('GPU');
    } catch (_) {
      landmarker = await make('CPU');
    }
    return true;
  })().finally(() => { preparing = null; });
  return preparing;
}

// ===== Palm model =====
// The real palm embedder (models/palm_embedding.onnx), run by onnxruntime-web on WebAssembly,
// single-threaded (the app isn't cross-origin isolated, so no SharedArrayBuffer). The file is
// checked against the sha256 in models/palm_embedding.json before it's used. Without a model
// the Dart stub ("palm-0") runs.

let ortSession = null;
let ortLoading = null;
let ort = null;

async function sha256Hex(buf) {
  const d = new Uint8Array(await crypto.subtle.digest('SHA-256', buf));
  return Array.from(d, (b) => b.toString(16).padStart(2, '0')).join('');
}

/**
 * The response body, reporting the share downloaded (0..1) to `onProgress` as it arrives. Only
 * when the size is known and the body isn't compressed (then Content-Length isn't the size we
 * read); otherwise no reports, and the app's bar estimates instead.
 */
async function readWithProgress(res, onProgress) {
  const total = Number(res.headers.get('content-length')) || 0;
  if (!res.body || !total || res.headers.get('content-encoding') || typeof onProgress !== 'function') return res.arrayBuffer();
  const reader = res.body.getReader();
  const chunks = [];
  let got = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    chunks.push(value);
    got += value.length;
    try { onProgress(Math.min(1, got / total)); } catch (_) {}
  }
  return new Blob(chunks).arrayBuffer();
}

/**
 * Loads the palm model. Resolves to its model_version, or null when there is none.
 * `onProgress(share)` follows the download; `onCompile()` runs when it starts getting the model
 * ready to use. Both optional; a caller joining a load already under way gets neither.
 */
export function prepareEmbedder(onProgress, onCompile) {
  if (ortSession) return Promise.resolve(ortSession.version);
  ortLoading ??= (async () => {
    const meta = await fetch(BASE + 'models/palm_embedding.json', { cache: 'no-cache' }).then((r) => (r.ok ? r.json() : null)).catch(() => null);
    if (!meta || !meta.model_version || !meta.onnx_sha256) return null;
    // Keyed by its hash, so the year-long cache still picks up a new model.
    const res = await fetch(BASE + 'models/palm_embedding.onnx?v=' + encodeURIComponent(meta.onnx_sha256));
    if (!res.ok) return null;
    const bytes = await readWithProgress(res, onProgress);
    try { if (typeof onCompile === 'function') onCompile(); } catch (_) {}
    if ((await sha256Hex(bytes)) !== meta.onnx_sha256) throw new Error('model_failed');
    ort ??= await import('./vendor/ort-1.22.0/ort.wasm.min.mjs');
    ort.env.wasm.wasmPaths = BASE + 'vendor/ort-1.22.0/';
    ort.env.wasm.numThreads = 1;
    ort.env.wasm.proxy = false;
    const session = await ort.InferenceSession.create(new Uint8Array(bytes), { executionProviders: ['wasm'], graphOptimizationLevel: 'all' });
    ortSession = { session, version: meta.model_version, input: session.inputNames[0], output: session.outputNames[0] };
    return meta.model_version;
  })().finally(() => { ortLoading = null; });
  return ortLoading;
}

/** CLAHE'd 224×224 uint8 crop → unit 256-D Float32Array. */
export async function embed(crop) {
  if (!ortSession) throw new Error('model_failed');
  const x = new Float32Array(224 * 224);
  for (let i = 0; i < x.length; i++) x[i] = crop[i] / 255;
  const out = await ortSession.session.run({ [ortSession.input]: new ort.Tensor('float32', x, [1, 224, 224, 1]) });
  const v = Float32Array.from(out[ortSession.output].data);
  let n = 0;
  for (const f of v) n += f * f;
  n = Math.sqrt(n) || 1;
  for (let i = 0; i < v.length; i++) v[i] /= n;
  return v;
}

/** The <video> element shown by the preview. Created once and reused. */
export function videoElement() {
  if (!video) {
    video = document.createElement('video');
    video.setAttribute('playsinline', '');
    video.setAttribute('autoplay', '');
    video.muted = true;
    // Selfie view, like the phone preview.
    video.style.cssText = 'width:100%;height:100%;object-fit:cover;background:#000';
  }
  return video;
}

/**
 * Opens the 'front' or 'back' camera (switching if another is open). Resolves to
 * {width, height, facing} or rejects with 'camera_denied' / 'camera_failed'. A device with one
 * camera (most laptops) opens that one whatever is asked; `facing` says which it really is.
 */
// Opens run one at a time. The screens and the preview widget both open the camera when a
// capture starts; two getUserMedia calls in flight used to leave one stream running that
// nothing tracked or stopped. On a phone that orphan keeps the back camera busy, so the next
// front-camera open never delivered a frame.
let opening = Promise.resolve();
const FIRST_FRAME_MS = 8000;

export function openCamera(want = 'front') {
  const run = opening.then(() => openCameraNow(want));
  opening = run.catch(() => {});
  return run;
}

async function openCameraNow(want) {
  const v = videoElement();
  if (stream && (streamWant !== want || !stream.getVideoTracks().some((t) => t.readyState === 'live'))) closeCamera();
  if (!stream) {
    if (!navigator.mediaDevices || !navigator.mediaDevices.getUserMedia) throw new Error('camera_failed');
    let s;
    try {
      s = await navigator.mediaDevices.getUserMedia({
        audio: false,
        video: { facingMode: { ideal: want === 'back' ? 'environment' : 'user' }, width: { ideal: 1280 }, height: { ideal: 720 }, frameRate: { ideal: 30 } },
      });
    } catch (e) {
      const name = e && e.name;
      throw new Error(name === 'NotAllowedError' || name === 'SecurityError' ? 'camera_denied' : 'camera_failed');
    }
    stream = s;
    v.srcObject = stream;
    const st = stream.getVideoTracks()[0]?.getSettings?.() || {};
    // Browsers that don't report facingMode (desktop webcams) have a front-style camera.
    streamFacing = st.facingMode === 'environment' ? 'back' : 'front';
    streamWant = want;
  }
  // Selfie (mirrored) view for the front camera only. Analysis frames are always mirrored.
  v.style.transform = streamFacing === 'front' ? 'scaleX(-1)' : 'none';
  await v.play().catch(() => {});
  if (!v.videoWidth) {
    // A camera that opens but never sends a frame (held by another tab or app) used to hang
    // here forever, before the capture watchdog had started. Fail instead.
    const ok = await new Promise((res) => {
      const t = setTimeout(() => res(false), FIRST_FRAME_MS);
      v.addEventListener('loadedmetadata', () => { clearTimeout(t); res(true); }, { once: true });
    });
    if (!ok || !v.videoWidth) {
      closeCamera();
      throw new Error('camera_failed');
    }
  }
  return { width: v.videoWidth, height: v.videoHeight, facing: streamFacing, torch: hasTorch() };
}

export function closeCamera() {
  if (stream) {
    for (const t of stream.getTracks()) t.stop();
    stream = null;
    streamFacing = null;
    streamWant = null;
  }
  if (video) video.srcObject = null;
}

export function nowUs() {
  return Math.round(performance.now() * 1000);
}

/**
 * One analysis frame: the camera image mirrored (selfie view, as the phones use) and scaled so
 * its longer side is at most 640, plus the hand found in it. Returns null when no frame is ready.
 * {rgba: Uint8ClampedArray, w, h, tUs, landmarks: Float32Array(63) | null, handed: string}
 */
export function grab() {
  if (!video || video.readyState < 2 || !video.videoWidth || !landmarker) return null;
  const s = Math.min(1, MAX_SIDE / Math.max(video.videoWidth, video.videoHeight));
  const w = Math.round(video.videoWidth * s);
  const h = Math.round(video.videoHeight * s);
  if (!canvas || canvas.width !== w || canvas.height !== h) {
    canvas = typeof OffscreenCanvas !== 'undefined' ? new OffscreenCanvas(w, h) : Object.assign(document.createElement('canvas'), { width: w, height: h });
    ctx = canvas.getContext('2d', { willReadFrequently: true });
  }
  ctx.setTransform(-1, 0, 0, 1, w, 0);
  ctx.drawImage(video, 0, 0, w, h);
  ctx.setTransform(1, 0, 0, 1, 0, 0);
  const tUs = nowUs();
  const img = ctx.getImageData(0, 0, w, h);
  let ts = Math.floor(tUs / 1000);
  if (ts <= lastTs) ts = lastTs + 1;
  lastTs = ts;
  const r = landmarker.detectForVideo(canvas, ts);
  let landmarks = null;
  let handed = '';
  let roi = null;
  const hand = r && r.landmarks && r.landmarks[0];
  if (hand && hand.length === 21) {
    if (Math.max(video.videoWidth, video.videoHeight) > MAX_SIDE) roi = palmRegion(hand);
    landmarks = new Float32Array(63);
    for (let i = 0; i < 21; i++) {
      landmarks[i * 3] = hand[i].x;
      landmarks[i * 3 + 1] = hand[i].y;
      landmarks[i * 3 + 2] = hand[i].z;
    }
    const cat = (r.handedness && r.handedness[0] && r.handedness[0][0]) || null;
    handed = cat && cat.categoryName ? cat.categoryName.toLowerCase() : '';
  }
  return { rgba: img.data, w, h, tUs, landmarks, handed, roi };
}

// ===== Device key =====
// A non-extractable P-256 key in IndexedDB. It shows later requests come from the same
// browser; it can't show the camera is real (that's why web tills always ask for the PIN).

const DB = 'zend-ziro';
const STORE = 'keys';

function db() {
  return new Promise((res, rej) => {
    const r = indexedDB.open(DB, 1);
    r.onupgradeneeded = () => r.result.createObjectStore(STORE);
    r.onsuccess = () => res(r.result);
    r.onerror = () => rej(r.error);
  });
}

async function put(alias, value) {
  const d = await db();
  await new Promise((res, rej) => {
    const t = d.transaction(STORE, 'readwrite');
    t.objectStore(STORE).put(value, alias);
    t.oncomplete = res;
    t.onerror = () => rej(t.error);
  });
  d.close();
}

async function get(alias) {
  const d = await db();
  const v = await new Promise((res, rej) => {
    const r = d.transaction(STORE, 'readonly').objectStore(STORE).get(alias);
    r.onsuccess = () => res(r.result);
    r.onerror = () => rej(r.error);
  });
  d.close();
  return v;
}

async function del(alias) {
  const d = await db();
  await new Promise((res, rej) => {
    const t = d.transaction(STORE, 'readwrite');
    t.objectStore(STORE).delete(alias);
    t.oncomplete = res;
    t.onerror = () => rej(t.error);
  });
  d.close();
}

// The till's registration (device id + credential) is kept next to its key, in IndexedDB,
// so a browser stays set up after the tab closes. Session storage (where the app keeps
// everything else on the web) is wiped with the tab, which made every visit register a new
// till. The credential alone can't take payments: every request is also signed with the
// non-extractable key above.
export async function deviceRecordGet(alias) {
  const v = await get('record:' + alias);
  return typeof v === 'string' ? v : null;
}

export async function deviceRecordPut(alias, value) {
  await put('record:' + alias, value);
}

export async function deviceRecordDelete(alias) {
  await del('record:' + alias);
}

/** Creates (or replaces) the key. Resolves to the SEC1 uncompressed public key (65 bytes). */
export async function deviceKeyCreate(alias) {
  const pair = await crypto.subtle.generateKey({ name: 'ECDSA', namedCurve: 'P-256' }, false, ['sign', 'verify']);
  const pub = new Uint8Array(await crypto.subtle.exportKey('raw', pair.publicKey));
  await put(alias, { privateKey: pair.privateKey, publicKey: pub });
  return pub;
}

/** ECDSA P-256 over SHA-256(data), ASN.1 DER (what the enclave verifies). */
export async function deviceKeySign(alias, data) {
  const k = await get(alias);
  if (!k) throw new Error('key_failed');
  const raw = new Uint8Array(await crypto.subtle.sign({ name: 'ECDSA', hash: 'SHA-256' }, k.privateKey, data));
  return p1363ToDer(raw);
}

function derInt(b) {
  let i = 0;
  while (i < b.length - 1 && b[i] === 0) i++;
  let v = b.slice(i);
  if (v[0] & 0x80) v = Uint8Array.of(0, ...v);
  return Uint8Array.of(0x02, v.length, ...v);
}

export function p1363ToDer(sig) {
  const r = derInt(sig.slice(0, 32));
  const s = derInt(sig.slice(32, 64));
  return Uint8Array.of(0x30, r.length + s.length, ...r, ...s);
}

export function deviceModel() {
  const ua = navigator.userAgent || '';
  const m = ua.match(/\(([^)]+)\)/);
  const browser = /Edg\//.test(ua) ? 'Edge' : /CriOS|Chrome\//.test(ua) ? 'Chrome' : /FxiOS|Firefox\//.test(ua) ? 'Firefox' : /Safari\//.test(ua) ? 'Safari' : 'Browser';
  return ('Web ' + browser + ' ' + (m ? m[1].split(';').slice(0, 2).join(' ') : '')).trim().slice(0, 64);
}

// ===== Torch =====
// The open camera's light. Chrome on Android exposes it as a track capability; other browsers
// (Safari, desktop webcams) don't, and the scanner then hides its light button.

function hasTorch() {
  const t = stream && stream.getVideoTracks()[0];
  try {
    return !!(t && t.getCapabilities && t.getCapabilities().torch);
  } catch (_) {
    return false;
  }
}

/** Steady light on or off. Resolves true when it took effect. */
export async function setTorch(on) {
  const t = stream && stream.getVideoTracks()[0];
  if (!t || !hasTorch()) return false;
  try {
    await t.applyConstraints({ advanced: [{ torch: !!on }] });
    return true;
  } catch (_) {
    return false;
  }
}
