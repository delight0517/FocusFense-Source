// ‘끌려가는 중’ 알아채기: 행동 신호를 모으고, 가끔 묻고, 검증을 통과하면 멈춤 창을 띄웁니다.
// 주소·제목·그림·입력한 글자는 저장하지 않습니다.
(async () => {
  const s = await chrome.storage.local.get(['ffaOn', 'ffaCfg', 'ffaPull']);
  const on = s.ffaOn || {}, cfg = s.ffaCfg || {};
  if (!on.pull || cfg.offDate === FFA.day(new Date())) return;
  const $ = (q) => [...document.querySelectorAll(q)];
  const offWeek = !!on.weekSwap && FFA.offWeek(cfg.swapStart, new Date().toDateString()); // 끈 주: 묻기만 하고 끼어들지 않음
  const fresh = () => ({ samples: [], events: [], asked: {}, nextAsk: 0, sessionStart: 0, seen: 0, model: null, eval: null });
  const state = { ...fresh(), ...s.ffaPull };
  let view = '', w = null, streak = 0, returns = 0, lastTrigger = 0, triggers = [], open = false, pending = null;
  let lastY = scrollY, lastMove = Date.now(), hoverEl = null, sense = null, img = 0, hasImg = 0, vis = null;
  const vecs = new Map(); // 썸네일 주소 → 특징 숫자 (이 탭의 메모리에만)
  let seeing = PULL.visual(state.samples);
  const reset = () => (w = { dwell: 0, dist: 0, back: 0, pause: 0, rewind: 0, hover: 0, still: 0, keys: 0, recent: [], gazeHold: 0 });
  reset();

  async function save() {
    const cur = (await chrome.storage.local.get('ffaPull')).ffaPull;
    if (state.seen && !cur) { Object.assign(state, fresh()); return; } // 설정에서 ‘모두 지우기’를 눌렀음
    if (cur) { // 다른 탭이 적은 기록과 합칩니다.
      const join = (x = [], y = []) => [...new Map([...x, ...y].map((v) => [v.t, v])).values()].sort((p, q) => p.t - q.t);
      state.samples = join(cur.samples, state.samples);
      state.events = join(cur.events, state.events);
      for (const [d, n] of Object.entries(cur.asked || {})) if (d === FFA.day(new Date())) state.asked[d] = Math.max(n, state.asked[d] || 0);
      state.nextAsk = Math.max(state.nextAsk, cur.nextAsk || 0);
      state.snooze = Math.max(state.snooze || 0, cur.snooze || 0);
      state.lastAsk = Math.max(state.lastAsk || 0, cur.lastAsk || 0);
    }
    state.seen = 1;
    state.samples = state.samples.slice(-3000);
    state.events = state.events.slice(-1000);
    await chrome.storage.local.set({ ffaPull: state });
  }

  addEventListener('scroll', (e) => {
    const el = e.target === document ? document.scrollingElement : e.target;
    const y = el?.scrollTop ?? scrollY, dy = y - lastY;
    lastY = y; w.dist += Math.min(Math.abs(dy), 2000); if (dy < -40) w.back++;
    lastMove = Date.now();
  }, true);
  addEventListener('mousemove', () => (lastMove = Date.now()), { passive: true });
  addEventListener('keydown', () => { w.keys++; lastMove = Date.now(); }, true);
  addEventListener('seeking', (e) => { const v = e.target; if (v.currentTime < (v._ffaT || 0) - 1) w.rewind++; }, true);
  addEventListener('timeupdate', (e) => { if (!e.target.seeking) e.target._ffaT = e.target.currentTime; }, true);
  addEventListener('mouseover', (e) => { hoverEl = e.target.closest?.('img, video, ytd-thumbnail, yt-thumbnail-view-model') || null; }, true);
  document.addEventListener('visibilitychange', () => { if (document.visibilityState === 'visible') returns++; else settle(); });

  const media = () => $('video, ytd-thumbnail img, yt-thumbnail-view-model img, article img')
    .map((el) => ({ el, r: el.getBoundingClientRect() }))
    .filter(({ r }) => r.width > 120 && r.height > 90 && r.bottom > 0 && r.top < innerHeight);

  function features() {
    const now = Date.now(), h = new Date(now).getHours() + new Date(now).getMinutes() / 60;
    const recent = w.recent.reduce((a, v) => a + v, 0) / (w.recent.length || 1), mean = w.dist / (w.dwell || 1);
    const live = sense && now - sense.at < 5000 ? sense : {};
    return {
      f: {
        dwell: Math.min(w.dwell, 300), back: w.back, pause: w.pause, speed: +mean.toFixed(1), slow: +(mean - recent).toFixed(1), rewind: w.rewind,
        hover: w.hover, still: w.still / (w.dwell || 1), keys: w.keys, returns, session: Math.min((now - state.sessionStart) / 60000, 240),
        hourSin: Math.sin(h / 24 * 2 * Math.PI), hourCos: Math.cos(h / 24 * 2 * Math.PI),
        shorts: /^\/(shorts|reels?)\//.test(location.pathname) ? 1 : 0, streak, playing: $('video').some((v) => !v.paused) ? 1 : 0,
        img, hasImg, gazeHold: w.gazeHold, blink: live.blink || 0, near: live.near || 0, hasGaze: live.gaze ? 1 : 0,
        hr: live.hr || 0, hrv: live.hrv || 0, hasHr: live.hasHr ? 1 : 0,
      },
      text: PULL.textBins(document.title),
      ...(vis && { vis }),
    };
  }

  function box(text, buttons, full, wait = 0) {
    return new Promise((done) => {
      open = true;
      const b = document.createElement('div');
      b.id = 'ffa-pull';
      b.style.cssText = full
        ? 'position:fixed;inset:0;z-index:2147483647;background:#1d2320;color:#fff;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:16px;font:18px/1.6 system-ui;text-align:center;padding:24px'
        : 'position:fixed;right:16px;bottom:16px;z-index:2147483647;background:#1d2320;color:#fff;padding:12px 14px;border-radius:12px;font:14px/1.6 system-ui;box-shadow:0 4px 20px #0006';
      const p = document.createElement('div'); p.textContent = text; p.style.whiteSpace = 'pre-line'; b.append(p);
      const row = document.createElement('div'); b.append(row);
      const timer = full ? 0 : setTimeout(() => close(null), 30000);
      const close = (label) => { clearTimeout(timer); b.remove(); open = false; done(label); };
      buttons.forEach((label, i) => {
        const btn = document.createElement('button');
        btn.textContent = label;
        btn.style.cssText = full && i ? 'margin:4px;padding:6px 10px;font:13px system-ui;color:#fff;background:transparent;border:1px solid #fff6;border-radius:8px'
          : 'margin:4px;padding:10px 18px;font:inherit;color:#000;background:#fff;border:0;border-radius:8px';
        btn.onclick = () => close(label);
        // 숨 쉬기: ‘계속’만 잠깐 잠급니다. 닫기는 언제나 됩니다.
        if (wait && label === '계속') { btn.disabled = true; setTimeout(() => (btn.disabled = false), wait * 1000); }
        row.append(btn);
      });
      document.body.append(b);
    });
  }

  async function record(snap, y, src) {
    state.samples.push({ t: Date.now(), y, src, ...snap });
    const n = state.samples.length;
    if (n % 10 === 0) { state.eval = PULL.evaluate(state.samples); state.model = n >= 30 ? PULL.train(state.samples) : null; seeing = PULL.visual(state.samples); }
    await save();
  }

  function settle() { // 멈춤 창 판단 뒤 같은 화면에 더 머문 시간
    if (!pending) return;
    state.events.push({ t: pending.t, shown: pending.shown, style: pending.style, stay: Math.round((Date.now() - pending.t) / 1000) });
    pending = null;
    save();
  }

  // src 'ask'는 아무 때나 물은 답(채점에 씀), 'unsure'는 헷갈려서 물은 답(배우는 데만 씀)
  async function ask(src = 'ask') {
    const cur = (await chrome.storage.local.get('ffaPull')).ffaPull;
    if (cur) {
      state.asked = { ...state.asked, ...cur.asked };
      state.lastAsk = Math.max(state.lastAsk || 0, cur.lastAsk || 0);
      if (src === 'ask' && (cur.nextAsk || 0) > Date.now()) { state.nextAsk = cur.nextAsk; return; }
    }
    if (src === 'unsure' && Date.now() - (state.lastAsk || 0) < 30 * 60000) return;
    const day = FFA.day(new Date());
    if ((state.asked[day] || 0) >= (on.smartAsk ? 4 : 6)) return;
    state.asked = { [day]: (state.asked[day] || 0) + 1 };
    state.lastAsk = Date.now();
    // 덜 묻기를 켜면 아무 때나 묻는 간격을 두 배로
    if (src === 'ask') state.nextAsk = Date.now() + (5 + Math.random() * 20) * (on.smartAsk ? 2 : 1) * 60000;
    await save();
    const snap = features();
    const a = await box('방금 여기에 붙들려 있었나요?', ['예', '아니요', '넘기기']);
    if (a === '예' || a === '아니요') await record(snap, a === '예' ? 1 : 0, src); else await save();
  }

  // 언제 끼어들지: 검증 통과면 내 모델, 검증에서 지면 시간 규칙, 아직이면 연습을 켠 때만 시간 규칙
  function flagged(snap) {
    const e = state.eval;
    if (e?.ready && e.useModel && state.model) return PULL.predict(state.model, snap) >= e.threshold;
    if (e?.ready || on.pullPractice) return snap.f.dwell >= 45;
    return false;
  }

  // 멈춤 방식 세 가지. ‘비교’를 켜면 섞어서 띄우고, 그 뒤 머문 시간을 방식별로 봅니다.
  const STYLES = ['ask', 'breath', 'close'];
  const reason = (snap) => (state.eval?.ready && state.eval.useModel && state.model ? PULL.why(state.model, snap) : '한 화면에 45초 넘게 머물러서');

  // 닫기를 눌렀을 때: 적어 둔 할 일이 있으면 그리로 보냅니다.
  async function leave() {
    const todo = FFA.todoFor(cfg.todo, new Date().getHours());
    if (todo?.url) return chrome.runtime.sendMessage({ ffa: 'go', url: todo.url });
    if (todo) await box(`이제 할 일: ${todo.name}`, ['하러 가기'], true);
    chrome.runtime.sendMessage({ ffa: 'close' });
  }

  async function nudge(snap) {
    const now = Date.now();
    if (offWeek) return;
    triggers = triggers.filter((t) => now - t < 3600000);
    if (triggers.length >= 3 || now - lastTrigger < 300000 || (state.snooze || 0) > now) return;
    triggers.push(now); lastTrigger = now;
    const show = !state.eval?.ready || Math.random() < 0.5; // 효과 비교: 검증 뒤에는 절반만 띄움
    const style = on.pauseCompare ? STYLES[Math.floor(Math.random() * STYLES.length)] : 'ask';
    pending = { t: now, shown: show, style };
    if (!show) return;
    const playing = $('video').filter((v) => !v.paused);
    playing.forEach((v) => v.pause());
    const q = { ask: '잠깐, 지금 보는 것이 찾던 것인가요?', breath: '10초만 천천히 숨 쉬어 볼까요?', close: '여기서 닫아도 괜찮아요.' }[style];
    const a = await box(`${q}\n(${reason(snap)} 떴어요)`, ['닫기', '계속', '아니에요', '한 시간 끄기'], true, style === 'breath' ? 10 : 0);
    if (a === '닫기') { settle(); await leave(); return; }
    playing.forEach((v) => v.play()?.catch(() => {}));
    if (a === '아니에요') await record(snap, 0, 'overlay');
    if (a === '한 시간 끄기') { state.snooze = Date.now() + 3600000; await save(); }
  }

  const src = (el) => el.currentSrc || el.poster || el.src;
  async function score() {
    if (!on.pullImage && !on.pullVeil && !on.veilStrong) return;
    // 마우스를 올렸거나 눈이 머문 그림을 먼저, 그다음 화면에 보이는 그림
    const shown = media().map(({ el }) => el), look = shown.find((el) => el === lastGazeEl || el === hoverEl || hoverEl?.contains?.(el));
    const urls = [...new Set([look, ...shown].filter(Boolean).map(src).filter((u) => /^https:/.test(u)))].slice(0, on.pullVeil || on.veilStrong ? 12 : 4);
    if (!urls.length) { img = 0; vis = null; return; }
    const r = await chrome.runtime.sendMessage({ ffa: 'score', urls }).catch(() => null);
    if (!r?.ok) return;
    img = +r.score.toFixed(3); hasImg = 1;
    for (const it of r.items || []) vecs.set(it.url, it.vec);
    const main = (look && r.items?.find((it) => it.url === src(look))) || [...(r.items || [])].sort((a, b) => b.score - a.score)[0];
    vis = main?.vec || null;
    if (offWeek) return;
    for (const it of r.items || []) if (it.score >= STRONG) strong.add(it.url);
    veil(shown);
    veilStrong(shown);
  }

  const STRONG = 0.6, strong = new Set();
  function veilStrong(shown) {
    if (!on.veilStrong) return;
    for (const el of shown) {
      const hide = strong.has(src(el));
      if (hide) el.style.filter = 'grayscale(1) blur(14px)';
      else if (el._ffaStrong) el.style.filter = '';
      el._ffaStrong = hide;
    }
  }

  // 붙들리기 전에: 내 그림 모델이 확신하는 썸네일만 옅게. 올려 두면 원래대로.
  // 효과를 확인하려고 후보의 절반만 가리고, 눌렀는지를 둘 다 셉니다.
  const coin = (u) => [...u].reduce((a, c) => (a * 31 + c.charCodeAt(0)) >>> 0, 7) % 2;
  function veil(shown) {
    if (!on.pullVeil || !seeing.use) return;
    shown = shown.filter((el) => !(on.veilStrong && strong.has(src(el))));
    for (const el of shown) {
      const u = src(el), v = vecs.get(u);
      if (!v || el._ffaVeil === u) continue;
      el._ffaVeil = u;
      el.style.filter = '';
      if (PULL.predict(seeing.model, { f: {}, vis: v }) < seeing.threshold) { delete el.dataset.ffaPick; continue; }
      const hide = coin(u) === 1;
      el.dataset.ffaPick = hide ? 'veiled' : 'open';
      if (!hide) continue;
      el.style.filter = 'grayscale(1) blur(6px)';
      el.addEventListener('mouseenter', () => (el.style.filter = ''));
      el.addEventListener('mouseleave', () => { if (el.dataset.ffaPick === 'veiled') el.style.filter = 'grayscale(1) blur(6px)'; });
    }
  }
  addEventListener('click', (e) => {
    const hit = e.target.closest?.('[data-ffa-pick]') || e.target.closest?.('a')?.querySelector('[data-ffa-pick]');
    if (!hit) return;
    state.events.push({ t: Date.now(), veil: hit.dataset.ffaPick });
    save();
  }, true);

  let ticks = 0, lastGazeEl = null;
  async function second() {
    if (document.visibilityState !== 'visible') return;
    const now = Date.now();
    if (!state.sessionStart || now - (state.lastSeen || 0) > 600000) state.sessionStart = now;
    state.lastSeen = now;
    const path = location.pathname + location.search;
    if (path !== view) { settle(); streak = /^\/(shorts|reels?)\//.test(location.pathname) ? streak + 1 : 0; view = path; reset(); img = 0; vis = null; }
    ticks++; w.dwell++;
    const moved = Math.abs(scrollY - (w.y ?? scrollY)); w.y = scrollY;
    w.recent.push(moved); if (w.recent.length > 10) w.recent.shift();
    if (now - lastMove > 4000) w.still++;
    if (w.recent.slice(-3).every((v) => v < 5) && w.recent.at(-4) > 100) w.pause++;
    if (hoverEl?.matches(':hover')) w.hover++;
    sense = (await chrome.storage.local.get('ffaSense')).ffaSense;
    if (sense?.gaze && now - sense.at < 5000) {
      const x = sense.gaze.x - screenX, y = sense.gaze.y - screenY - (outerHeight - innerHeight), m = sense.gaze.err || 100;
      const hit = media().find(({ r }) => x > r.left - m && x < r.right + m && y > r.top - m && y < r.bottom + m)?.el || null;
      w.gazeHold = hit && hit === lastGazeEl ? w.gazeHold + 1 : 0;
      lastGazeEl = hit;
    }
    if (ticks % (on.veilStrong ? 2 : 8) === 1) await score();
    if (ticks % 30 === 1) chrome.storage.local.set({ ffaAlive: now }); // 설정의 ‘설치 점검’이 읽습니다
    if (open || document.getElementById('ffa-card')) return;
    if (!state.nextAsk) state.nextAsk = now + (3 + Math.random() * 12) * 60000;
    if (now >= state.nextAsk) return ask();
    const snap = features();
    if (on.smartAsk && ticks % 5 === 0 && PULL.unsure(state.model, snap) && Date.now() - (state.lastAsk || 0) >= 30 * 60000) return ask('unsure');
    if (ticks % 5 === 0 && !pending && flagged(snap)) await nudge(snap);
  }

  addEventListener('keydown', (e) => {
    if (e.altKey && e.code === 'KeyP') { e.preventDefault(); record(features(), 1, 'self').then(() => box('적어 뒀어요.', ['확인'])); }
  }, true);
  globalThis.ffaPullTick = second;
  setInterval(second, 1000);
})();
