import { FaceLandmarker } from './vendor/mediapipe/vision_bundle.mjs';
const MODEL = 'https://huggingface.co/litert-community/MediaPipe-FaceLandmarker/resolve/main/face_landmarker.task';
const $ = (id) => document.getElementById(id);
const video = document.querySelector('video');
let land = null, stream = null, timer = null, map = null, err = 0, raw = null, blinks = [], closed = false, size0 = 0, size = 0;
let hr = 0, hrBase = 0, rr = [], hrAt = 0, device = null;

async function modelBytes() {
  const cache = await caches.open('ffa-model');
  let res = await cache.match(MODEL);
  if (!res) { res = await fetch(MODEL); if (!res.ok) throw new Error('모델을 받지 못했어요 ' + res.status); await cache.put(MODEL, res.clone()); }
  return new Uint8Array(await res.arrayBuffer());
}
function read() {
  if (!land || video.readyState < 2) return;
  const r = land.detectForVideo(video, performance.now()), p = r.faceLandmarks?.[0];
  if (!p) { raw = null; return; }
  const eye = (iris, a, b) => { const cx = (p[a].x + p[b].x) / 2, cy = (p[a].y + p[b].y) / 2, w = Math.hypot(p[b].x - p[a].x, p[b].y - p[a].y) || 1e-6; return [(p[iris].x - cx) / w, (p[iris].y - cy) / w]; };
  const L = eye(468, 33, 133), R = eye(473, 362, 263);
  size = Math.hypot(p[263].x - p[33].x, p[263].y - p[33].y);
  const mx = (p[33].x + p[263].x) / 2, my = (p[33].y + p[263].y) / 2;
  raw = [(L[0] + R[0]) / 2, (L[1] + R[1]) / 2, (p[1].x - mx) / size, (p[1].y - my) / size, mx, my];
  const blink = r.faceBlendshapes?.[0]?.categories.find((c) => c.categoryName === 'eyeBlinkLeft')?.score || 0;
  if (blink > 0.5 && !closed) blinks.push(Date.now());
  closed = blink > 0.5;
}
async function publish() {
  read();
  const now = Date.now();
  blinks = blinks.filter((t) => now - t < 60000);
  const out = { at: now };
  if (raw && map) { out.gaze = { ...PULL.gazeAt(map, raw), err }; out.blink = blinks.length; out.near = +(size / (size0 || size) - 1).toFixed(3); }
  const live = now - hrAt < 5000;
  if (live) { hrBase = hrBase ? hrBase * 0.995 + hr * 0.005 : hr; out.hr = +(hr - hrBase).toFixed(1); out.hrv = +PULL.hrv(rr).toFixed(1); out.hasHr = true; }
  await chrome.storage.local.set({ ffaSense: out });
  $('status').textContent = [stream ? (raw ? (map ? `카메라 켜짐, 시선 오차 약 ${Math.round(err)}px` : '얼굴을 찾았어요') : '얼굴이 안 보여요') : '카메라 꺼짐', live ? `심박 ${hr}` : '심박계 없음'].join(' · ');
}
const wait = (ms) => new Promise((r) => setTimeout(r, ms));
async function look(px, py) {
  $('dot').style.left = px + '%'; $('dot').style.top = py + '%';
  await wait(900);
  const got = [];
  for (let i = 0; i < 10; i++) { read(); if (raw) got.push(raw); await wait(80); }
  if (got.length < 5) return null;
  const r = $('dot').getBoundingClientRect();
  return { g: got[0].map((_, j) => got.reduce((a, v) => a + v[j], 0) / got.length), x: screenX + r.left + r.width / 2, y: screenY + (outerHeight - innerHeight) + r.top + r.height / 2, size };
}
async function calibrate() {
  $('cal').style.display = 'block';
  await document.documentElement.requestFullscreen().catch(() => {});
  const train = [], test = [];
  for (const y of [8, 50, 92]) for (const x of [8, 50, 92]) { const p = await look(x, y); if (p) train.push(p); }
  for (const [x, y] of [[30, 30], [70, 30], [30, 70], [70, 70]]) { const p = await look(x, y); if (p) test.push(p); }
  $('cal').style.display = 'none';
  if (document.fullscreenElement) await document.exitFullscreen();
  if (train.length < 7 || !test.length) { map = null; alert('얼굴이 잘 안 잡혔어요. 밝은 곳에서 다시 해 주세요.'); return; }
  map = PULL.gazeFit(train);
  size0 = train.reduce((a, p) => a + p.size, 0) / train.length;
  err = test.reduce((a, p) => { const q = PULL.gazeAt(map, p.g); return a + Math.hypot(q.x - p.x, q.y - p.y); }, 0) / test.length;
}
const loop = () => { timer ||= setInterval(publish, 1000); };
$('cam').onclick = async () => {
  try {
    $('status').textContent = '준비 중…';
    stream ||= await navigator.mediaDevices.getUserMedia({ video: { width: 640, height: 480 } });
    video.srcObject = stream; await video.play();
    land ||= await FaceLandmarker.createFromOptions(
      { wasmLoaderPath: 'vendor/mediapipe/vision_wasm_internal.js', wasmBinaryPath: 'vendor/mediapipe/vision_wasm_internal.wasm' },
      { baseOptions: { modelAssetBuffer: await modelBytes() }, runningMode: 'VIDEO', outputFaceBlendshapes: true, numFaces: 1 });
    await calibrate(); loop();
  } catch (e) { $('status').textContent = '카메라를 쓰지 못했어요: ' + e.message; }
};
$('heart').onclick = async () => {
  try {
    device = await navigator.bluetooth.requestDevice({ filters: [{ services: ['heart_rate'] }] });
    const c = await (await (await device.gatt.connect()).getPrimaryService('heart_rate')).getCharacteristic('heart_rate_measurement');
    c.addEventListener('characteristicvaluechanged', () => { const v = PULL.parseHr(c.value); hr = v.hr; rr = rr.concat(v.rr).slice(-30); hrAt = Date.now(); });
    await c.startNotifications(); loop();
  } catch (e) { $('status').textContent = '심박계를 연결하지 못했어요: ' + e.message; }
};
const off = () => { clearInterval(timer); timer = null; stream?.getTracks().forEach((t) => t.stop()); stream = null; raw = null; map = null; hrAt = 0; device?.gatt?.disconnect(); chrome.storage.local.remove('ffaSense'); $('status').textContent = '꺼짐'; };
$('stop').onclick = off;
addEventListener('pagehide', off);
