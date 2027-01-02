// ‘끌려가는 중’ 추정 계산. 화면과 저장소를 건드리지 않습니다.
var PULL = (() => {
  const BINS = 32, VIS = 64; // VIS: 썸네일 특징 숫자(그림으로 되돌릴 수 없게 줄인 것)
  const NUM = ['dwell', 'back', 'pause', 'speed', 'slow', 'rewind', 'hover', 'still', 'keys', 'returns', 'session', 'hourSin', 'hourCos', 'shorts', 'streak', 'playing',
    'img', 'hasImg', 'gazeHold', 'blink', 'near', 'hasGaze', 'hr', 'hrv', 'hasHr'];
  // 제목 글자를 두 글자씩 해시한 칸. 글 자체는 남기지 않습니다.
  function textBins(s) {
    const v = new Array(BINS).fill(0), t = String(s || '').toLowerCase().replace(/[^\p{L}\p{N}]+/gu, ' ').trim();
    for (let i = 0; i < t.length - 1; i++) v[(t.charCodeAt(i) * 31 + t.charCodeAt(i + 1)) % BINS]++;
    const n = Math.hypot(...v) || 1;
    return v.map((x) => +(x / n).toFixed(3));
  }
  const zeros = (n) => new Array(n).fill(0);
  const row = (s) => [...NUM.map((k) => +s.f[k] || 0), ...(s.text || zeros(BINS)), ...(s.vis || zeros(VIS))];
  // 긴 특징을 항상 같은 ±1 섞기로 64개로 줄입니다.
  function shrink(v, n = VIS) {
    const out = zeros(n);
    let x = 12345;
    for (let i = 0; i < v.length; i++) for (let j = 0; j < n; j++) { x ^= x << 13; x ^= x >>> 17; x ^= x << 5; out[j] += x & 1 ? v[i] : -v[i]; }
    const len = Math.hypot(...out) || 1;
    return out.map((a) => +(a / len).toFixed(3));
  }
  const sig = (z) => 1 / (1 + Math.exp(-z));
  function train(samples, { epochs = 300, lr = 0.1, l2 = 0.02 } = {}) {
    const X = samples.map(row), y = samples.map((s) => s.y), d = NUM.length + BINS + VIS, n = X.length || 1;
    const mean = new Array(d).fill(0), sd = new Array(d).fill(1);
    for (let j = 0; j < NUM.length; j++) {
      mean[j] = X.reduce((a, r) => a + r[j], 0) / n;
      sd[j] = Math.sqrt(X.reduce((a, r) => a + (r[j] - mean[j]) ** 2, 0) / n) || 1;
    }
    const Z = X.map((r) => r.map((x, j) => (x - mean[j]) / sd[j])), w = new Array(d).fill(0);
    let b = 0;
    for (let e = 0; e < epochs; e++) {
      const g = w.map((x) => x * l2);
      let gb = 0;
      for (let i = 0; i < Z.length; i++) {
        let z = b; for (let j = 0; j < d; j++) z += w[j] * Z[i][j];
        const err = (sig(z) - y[i]) / n;
        for (let j = 0; j < d; j++) g[j] += err * Z[i][j];
        gb += err;
      }
      for (let j = 0; j < d; j++) w[j] -= lr * g[j];
      b -= lr * gb;
    }
    return { mean, sd, w, b };
  }
  function predict(m, s) {
    const r = row(s);
    let z = m.b; for (let j = 0; j < r.length; j++) z += m.w[j] * (r[j] - m.mean[j]) / m.sd[j];
    return sig(z);
  }
  // 멈춤 창이 왜 떴는지: 모델에서 점수를 가장 많이 올린 신호 한 가지
  const WHY = { dwell: '한 화면에 오래 머물러서', back: '되올림이 잦아서', pause: '멈춰 보는 일이 잦아서', slow: '평소보다 스크롤이 느려져서', rewind: '되감기가 잦아서',
    hover: '그림 위에 오래 머물러서', still: '손이 멈춘 시간이 길어서', returns: '탭으로 자꾸 돌아와서', session: '이어서 본 시간이 길어서', shorts: '쇼츠를 보고 있어서',
    streak: '쇼츠를 연달아 봐서', img: '썸네일 자극 점수가 높아서', gazeHold: '눈이 한 그림에 오래 머물러서', near: '화면에 가까워져서', hr: '심박이 평소와 달라서' };
  function why(m, s) {
    const r = row(s);
    let best = '', top = 0;
    NUM.forEach((k, j) => { const c = m.w[j] * (r[j] - m.mean[j]) / m.sd[j]; if (WHY[k] && c > top) { top = c; best = WHY[k]; } });
    return best || '지금까지의 답과 비슷한 순간이라서';
  }
  // 모델이 가장 헷갈리는 순간(예·아니요가 반반에 가까움)
  const unsure = (m, s) => !!m && Math.abs(predict(m, s) - 0.5) < 0.15;
  function auc(scores, y) {
    let good = 0, all = 0;
    for (let i = 0; i < y.length; i++) for (let k = 0; k < y.length; k++) if (y[i] === 1 && y[k] === 0) { all++; good += scores[i] > scores[k] ? 1 : scores[i] === scores[k] ? 0.5 : 0; }
    return all ? good / all : 0.5;
  }
  // 채점: 아무 때나 물은 답의 뒤쪽 25%로만. 학습은 그보다 앞 시간의 모든 답.
  function evaluate(samples, minN = 200, minPos = 50) {
    const asked = samples.filter((s) => s.src === 'ask').sort((a, b) => a.t - b.t);
    const out = { n: asked.length, pos: asked.filter((s) => s.y === 1).length, ready: false, useModel: false };
    if (out.n < minN || out.pos < minPos) return out;
    const cut = asked[Math.floor(asked.length * 0.75)].t;
    const tr = samples.filter((s) => s.t < cut).sort((a, b) => a.t - b.t), te = asked.filter((s) => s.t >= cut), y = te.map((s) => s.y);
    const m = train(tr), byHour = {};
    for (const s of tr) { const h = new Date(s.t).getHours(); (byHour[h] ||= []).push(s.y); }
    const avg = (a, dflt = 0.5) => (a && a.length ? a.reduce((x, v) => x + v, 0) / a.length : dflt);
    const past = (s) => avg(samples.filter((p) => p.src === 'ask' && p.t < s.t).sort((a, b) => a.t - b.t).slice(-4).map((p) => p.y));
    out.auc = {
      model: auc(te.map((s) => predict(m, s)), y),
      dwell: auc(te.map((s) => s.f.dwell), y),
      hour: auc(te.map((s) => avg(byHour[new Date(s.t).getHours()])), y),
      past: auc(te.map(past), y),
    };
    // 문턱은 학습 구간에서 맞는 비율이 절반 이상이 되는 가장 낮은 값
    const scored = tr.map((s) => [predict(m, s), s.y]);
    let thr = 0.9;
    for (let c = 0.3; c <= 0.9; c += 0.05) { const hit = scored.filter((p) => p[0] >= c); if (hit.length && avg(hit.map((p) => p[1])) >= 0.5) { thr = c; break; } }
    const flagged = te.filter((s) => predict(m, s) >= thr);
    out.precision = flagged.length ? avg(flagged.map((s) => s.y)) : 0;
    out.threshold = thr;
    out.ready = true;
    out.useModel = out.auc.model >= 0.7 && out.auc.model >= Math.max(out.auc.dwell, out.auc.hour, out.auc.past) + 0.05 && out.precision >= 0.5;
    return out;
  }
  // 그림만 보고 ‘붙들릴 그림’을 미리 맞히는 개인 모델. 누구에게나 같은 자극 점수보다 나을 때만 씁니다.
  const look = (s) => ({ f: {}, vis: s.vis });
  function visual(samples, minN = 200, minPos = 50) {
    const all = samples.filter((s) => s.vis).sort((a, b) => a.t - b.t), asked = all.filter((s) => s.src === 'ask');
    const out = { n: asked.length, pos: asked.filter((s) => s.y === 1).length, ready: false, use: false, model: null };
    if (out.n < minN || out.pos < minPos) return out;
    const cut = asked[Math.floor(asked.length * 0.75)].t;
    const tr = all.filter((s) => s.t < cut).map((s) => ({ ...look(s), y: s.y })), te = asked.filter((s) => s.t >= cut), y = te.map((s) => s.y);
    const m = train(tr);
    out.auc = auc(te.map((s) => predict(m, look(s))), y);
    out.generic = auc(te.map((s) => s.f.img || 0), y);
    out.ready = true;
    out.use = out.auc >= 0.65 && out.auc >= out.generic + 0.05;
    if (!out.use) return out;
    const sure = tr.map((s) => [predict(m, s), s.y]);
    out.threshold = 0.9;
    for (let c = 0.3; c <= 0.9; c += 0.05) { const hit = sure.filter((p) => p[0] >= c); if (hit.length && hit.filter((p) => p[1]).length / hit.length >= 0.5) { out.threshold = +c.toFixed(2); break; } }
    out.model = train(all.map((s) => ({ ...look(s), y: s.y })));
    return out;
  }
  function gazeFit(points) { // points: [{g:[..], x, y}] 릿지 회귀
    const A = points.map((p) => [1, ...p.g]), d = A[0].length;
    const solve = (t) => {
      const M = [...Array(d)].map((_, i) => [...Array(d)].map((_, j) => A.reduce((a, r) => a + r[i] * r[j], 0) + (i === j && i ? 1e-4 : 0)).concat(A.reduce((a, r, k) => a + r[i] * t[k], 0)));
      for (let c = 0; c < d; c++) {
        let p = c; for (let r = c + 1; r < d; r++) if (Math.abs(M[r][c]) > Math.abs(M[p][c])) p = r;
        [M[c], M[p]] = [M[p], M[c]];
        for (let r = 0; r < d; r++) if (r !== c && M[c][c]) { const f = M[r][c] / M[c][c]; for (let k = c; k <= d; k++) M[r][k] -= f * M[c][k]; }
      }
      return M.map((r, i) => (r[i] ? r[d] / r[i] : 0));
    };
    return { x: solve(points.map((p) => p.x)), y: solve(points.map((p) => p.y)) };
  }
  const gazeAt = (m, g) => ({ x: [1, ...g].reduce((a, v, i) => a + v * m.x[i], 0), y: [1, ...g].reduce((a, v, i) => a + v * m.y[i], 0) });
  function hrv(rr) { if (rr.length < 3) return 0; let s = 0; for (let i = 1; i < rr.length; i++) s += (rr[i] - rr[i - 1]) ** 2; return Math.sqrt(s / (rr.length - 1)); }
  function parseHr(view) { // Bluetooth Heart Rate Measurement
    const flags = view.getUint8(0), wide = flags & 1;
    let i = wide ? 3 : 2;
    const hr = wide ? view.getUint16(1, true) : view.getUint8(1), rr = [];
    if (flags & 8) i += 2;
    if (flags & 16) for (; i + 1 < view.byteLength; i += 2) rr.push((view.getUint16(i, true) / 1024) * 1000);
    return { hr, rr };
  }
  return { BINS, VIS, NUM, why, unsure, shrink, visual, textBins, train, predict, auc, evaluate, gazeFit, gazeAt, hrv, parseHr };
})();
if (typeof module !== 'undefined') module.exports = PULL;
