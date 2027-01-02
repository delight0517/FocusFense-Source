(() => {
  const $ = (s) => document.querySelectorAll(s);
  const root = document.documentElement;
  const THUMBS = 'ytd-thumbnail img, yt-thumbnail-view-model img, article img';
  let on = {}, cfg = {}, day = null, sessionSec = 0, idleAt = Date.now(), shorts = 0, lastPath = '', lastBreak = 0, open = false, extra = 0;

  const save = (k, v) => chrome.storage.local.set({ [k]: v });
  async function addNote(kind, text) {
    if (!text) return;
    const { ffaNotes = [] } = await chrome.storage.local.get('ffaNotes');
    ffaNotes.push({ kind, text, url: location.href, at: Date.now() });
    await save('ffaNotes', ffaNotes.slice(-300));
    day.notes++;
  }

  // 멈춤 창. 언제나 닫을 수 있습니다.
  function card(text, { input, buttons = ['계속'], wait = 0 } = {}) {
    if (open) return Promise.resolve(null);
    open = true;
    const playing = [...$('video')].filter((v) => !v.paused);
    playing.forEach((v) => v.pause());
    return new Promise((done) => {
      const box = document.createElement('div');
      box.id = 'ffa-card';
      box.style.cssText = 'position:fixed;inset:0;z-index:2147483647;background:rgba(15,18,16,.94);color:#fff;display:flex;flex-direction:column;align-items:center;justify-content:center;gap:12px;font:16px/1.6 system-ui;padding:24px;text-align:center';
      const p = document.createElement('p'); p.textContent = text; box.append(p);
      let field = null;
      if (input) { field = document.createElement('textarea'); field.placeholder = input; field.style.cssText = 'width:min(90%,420px);height:80px;font:inherit;color:#000;background:#fff'; field.addEventListener('keydown', (e) => e.stopPropagation()); box.append(field); }
      const row = document.createElement('div'); box.append(row);
      const close = (label) => { box.remove(); open = false; playing.forEach((v) => v.play()?.catch(() => {})); done({ label, text: field ? field.value.trim() : '' }); };
      const btns = [...buttons, '닫기'].map((label) => { const b = document.createElement('button'); b.textContent = label; b.style.cssText = 'margin:4px;padding:10px 16px;font:inherit;color:#000;background:#fff;border:0;border-radius:8px'; b.onclick = () => close(label); row.append(b); return b; });
      if (wait) {
        btns.slice(0, -1).forEach((b) => (b.disabled = true));
        let left = wait; const tick = setInterval(() => { p.textContent = `${text} (${--left}초)`; if (left <= 0) { clearInterval(tick); p.textContent = text; btns.forEach((b) => (b.disabled = false)); } }, 1000);
      }
      document.body.append(box);
    });
  }

  function paint() {
    const now = new Date();
    let filter = '';
    if (on.fadeColor && FFA.night(now)) {
      const m = now.getHours() * 60 + now.getMinutes();
      filter += `saturate(${Math.max(0.15, 1 - 0.008 * m).toFixed(2)}) `;
    }
    if (on.riskHours && FFA.inRange(now.getHours(), +cfg.riskFrom, +cfg.riskTo)) filter += 'grayscale(1) ';
    if (on.idleDim && Date.now() - idleAt > 600000) filter += 'brightness(.35)';
    root.style.filter = filter.trim();
    let css = '';
    if (on.grayThumbs) css += `:is(${THUMBS}){filter:grayscale(1)!important}`;
    if (on.blurThumbs) css += `:is(${THUMBS}){filter:blur(12px)!important}:is(${THUMBS}):hover{filter:none!important}`;
    if (on.hideCounts) css += '#metadata-line span:first-child, ytd-watch-info-text, like-button-view-model .yt-spec-button-shape-next__button-text-content, .yt-content-metadata-view-model-wiz__metadata-row span, section span a[href$="/liked_by/"]{visibility:hidden!important}';
    if (on.nightAudio && FFA.night(now)) css += 'video{filter:brightness(.08)!important}';
    let style = document.getElementById('ffa-style');
    if (!style) { style = document.createElement('style'); style.id = 'ffa-style'; root.append(style); }
    if (style.textContent !== css) style.textContent = css;

    if (on.calmTitles) for (const el of $('#video-title, h1.ytd-watch-metadata yt-formatted-string, h3 a span')) { const t = FFA.calm(el.textContent); if (el.childElementCount === 0 && t !== el.textContent) el.textContent = t; }
    if (on.quietBadge) { const t = document.title.replace(/^\(\d+\+?\)\s*/, ''); if (t !== document.title) document.title = t; }
    if (on.volumeCap) for (const v of $('video')) if (v.volume > 0.6) v.volume = 0.6;

    const lines = [];
    if (on.nightNote && now.getHours() >= 1 && now.getHours() < 5) lines.push('지금 하고 싶은 것도 아침에 다시 보면 다를 수 있어요.');
    if (on.sleepLeft && FFA.night(now)) lines.push(`지금 끄면 ${FFA.sleepHours(now, +cfg.wake)}시간 잘 수 있어요.`);
    if (on.stopHint && sessionSec >= 1800) lines.push('30분이 넘었어요. 지금 멈춰도 괜찮아요.');
    if (on.inOut) lines.push(`오늘 ${Math.round(day.sec / 60)}분 봤고, ${day.notes}줄 남겼어요.`);
    let bar = document.getElementById('ffa-bar');
    if (!lines.length) { bar?.remove(); return; }
    if (!bar) { bar = document.createElement('div'); bar.id = 'ffa-bar'; bar.style.cssText = 'position:fixed;left:12px;bottom:12px;z-index:2147483646;background:#1d2320;color:#fff;padding:8px 12px;border-radius:10px;font:13px/1.5 system-ui;white-space:pre'; document.body.append(bar); }
    if (bar.textContent !== lines.join('\n')) bar.textContent = lines.join('\n');
  }

  async function onPage() {
    const path = location.pathname + location.search;
    if (path === lastPath) return;
    const first = lastPath === '';
    lastPath = path;
    const short = /^\/(shorts|reels?)\//.test(path);
    const home = location.pathname === '/';
    if (short && on.shortsBreak && ++shorts % 3 === 0) await card('쇼츠 3개를 봤어요. 여기서 한 번 끊어 볼까요?');
    if (short && on.askWhy && shorts % 10 <= 1) { const a = await card('왜 열었는지 한 줄만 적어 볼까요?', { input: '예: 잠깐 쉬려고' }); if (a) await addNote('why', a.text); }
    if (first && on.mood) { const a = await card('지금 어떤 상태예요?', { buttons: ['피곤', '심심', '불안', '외로움'] }); const tip = { 피곤: '2분만 눈 감고 누워 보기', 심심: '미뤄 둔 작업 파일 열어 보기', 불안: '걱정 한 줄 적고 할 일 하나 고르기', 외로움: '한 사람에게 안부 한 줄 보내기' }[a?.label]; if (tip) await card(tip); }
    if (first && on.selfNote && cfg.note) await card(cfg.note);
    if (first && home && on.wait90) await card('90초만 기다려 볼까요? 그 사이 마음이 바뀔 수 있어요.', { wait: 90 });
    if (home && on.homeConfirm) await card('홈 화면을 볼까요?', { buttons: ['볼게요'] });
    if (on.lectureAction && /\/watch/.test(path) && /강의|강좌|tutorial|lecture/i.test(document.title)) { const a = await card('이 강의에서 해 볼 것 하나를 적어 두면 좋아요.', { input: '예: 단축키 하나 써 보기' }); if (a) await addNote('action', a.text); }
  }

  let swap = null; // 번갈아 비교 중이면 'on' 또는 'off'
  async function second() {
    const today = FFA.day(new Date());
    if (day.date !== today) { day = { date: today, sec: 0, notes: 0 }; extra = 0; }
    const playing = [...$('video')].some((v) => !v.paused);
    if (document.visibilityState === 'visible') { sessionSec++; day.sec++; }
    if (day.sec % 10 === 0) {
      const { ffaDays = {} } = await chrome.storage.local.get('ffaDays');
      ffaDays[today] = day;
      await save('ffaDays', Object.fromEntries(Object.entries(ffaDays).slice(-14)));
      if (swap) {
        const { ffaSwap = {} } = await chrome.storage.local.get('ffaSwap');
        ffaSwap[today] = { sec: day.sec, off: swap === 'off' };
        await save('ffaSwap', Object.fromEntries(Object.entries(ffaSwap).slice(-120)));
      }
    }
    if (cfg.offDate === today) return;
    const idle = Date.now() - idleAt > 600000;
    if (on.idleAsk && idle && playing) { idleAt = Date.now(); const a = await card('지금 보던 내용에 한 문장만 남겨 볼까요?', { input: '내 생각' }); if (a) await addNote('idle', a.text); }
    const due = Math.floor(sessionSec / 1200);
    if (due > lastBreak) {
      lastBreak = due;
      if (on.mission) await card('방금 본 것 중 하나를 내 작업에 2분만 써 볼까요?');
      else if (on.rotateBreak) {
        const kind = due % 3;
        if (kind === 1) await card('일어나서 물 한 잔 어때요?');
        else if (kind === 2) await card('20초만 먼 곳을 보고 계속해요.', { wait: 20 });
        else await card('지금 보는 게 처음 찾던 것인가요?', { buttons: ['맞아요', '아니에요'] });
      }
    }
    if (on.memoUnlock || on.taper) {
      const limit = (on.taper ? FFA.allowance(+cfg.limit, cfg.taperStart, new Date().toDateString()) : +cfg.limit) + extra;
      if (day.sec >= limit * 60) {
        const a = await card(`오늘 정한 ${limit}분이 됐어요.` + (on.memoUnlock ? ' 지금까지 본 것 세 줄을 적으면 10분 더 볼 수 있어요.' : ''), on.memoUnlock ? { input: '세 줄', buttons: ['10분 더'] } : {});
        if (a && on.memoUnlock && a.label === '10분 더' && a.text.split('\n').filter(Boolean).length >= 3) { extra += 10; await addNote('memo', a.text); }
        else extra += on.memoUnlock ? 1 : 10;
      }
    }
    paint();
  }

  async function key(e) {
    if (!e.altKey) return;
    if (on.curiosity && e.code === 'KeyS') { e.preventDefault(); await addNote('later', document.title); await card('나중에 보기 상자에 넣었어요. 지금 하던 일로 돌아가요.'); }
    if (on.learned && e.code === 'KeyL') { e.preventDefault(); const a = await card('배운 점 한 줄', { input: '한 줄', buttons: ['저장'] }); if (a?.label === '저장') await addNote('learned', a.text); }
    if (on.ideaDump && e.code === 'KeyI') { e.preventDefault(); const a = await card('머릿속 생각을 다 적고 내일 봐요.', { input: '아이디어', buttons: ['저장'] }); if (a?.label === '저장') await addNote('idea', a.text); }
  }

  let wheelPending = null;
  function wheel(e) {
    if (!on.slowScroll || !FFA.night(new Date()) || e.ctrlKey || !e.cancelable || open) return;
    e.preventDefault();
    const scale = e.deltaMode === 1 ? 16 : 1;
    if (wheelPending) { wheelPending.y += e.deltaY * scale; return; }
    let el = e.target;
    while (el && el !== document.body && !(el.scrollHeight > el.clientHeight && /auto|scroll/.test(getComputedStyle(el).overflowY))) el = el.parentElement;
    wheelPending = { y: e.deltaY * scale, el: el && el !== document.body ? el : window };
    setTimeout(() => { const p = wheelPending; wheelPending = null; p.el.scrollBy(0, p.y); }, 100);
  }

  async function start() {
    const s = await chrome.storage.local.get(['ffaOn', 'ffaCfg', 'ffaDays']);
    on = s.ffaOn || {};
    cfg = { wake: 7, riskFrom: 23, riskTo: 2, limit: 60, note: '', taperStart: new Date().toDateString(), ...s.ffaCfg };
    const today = FFA.day(new Date());
    day = s.ffaDays?.[today] || { date: today, sec: 0, notes: 0 };
    if (cfg.offDate === today) on = {};
    else if (on.weekSwap) {
      swap = FFA.offWeek(cfg.swapStart, new Date().toDateString()) ? 'off' : 'on';
      // 끈 주에는 시간 재기와 남기기만 둡니다.
      if (swap === 'off') on = Object.fromEntries(['weekSwap', 'curiosity', 'learned', 'ideaDump', 'week'].map((k) => [k, on[k]]));
    }
    if (!Object.values(on).some(Boolean)) return;
    for (const n of ['mousemove', 'keydown', 'wheel', 'touchstart', 'click']) addEventListener(n, () => (idleAt = Date.now()), { passive: true, capture: true });
    addEventListener('keydown', key, true);
    addEventListener('wheel', wheel, { passive: false });
    paint(); await onPage();
    setInterval(() => { onPage(); }, 1000);
    setInterval(second, 1000);
  }
  globalThis.ffaStart = start();
})();
