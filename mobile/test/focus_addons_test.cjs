// node mobile/test/focus_addons_test.cjs  (npm i jsdom)
const assert = require('assert'), fs = require('fs'), path = require('path');
const { JSDOM } = require('jsdom');
const dir = path.join(__dirname, '../assets/browser_extensions/focus_addons');
const src = (f) => fs.readFileSync(path.join(dir, f), 'utf8');
const FFA = require(path.join(dir, 'core.js'));
const tick = () => new Promise((r) => setImmediate(r));
const flush = async () => { for (let i = 0; i < 10; i++) await tick(); };

async function page({ on, cfg = {}, at = '2027-01-02T14:00:00', url = 'https://www.youtube.com/watch?v=1', body = '', title = '영상', days } = {}) {
  const dom = new JSDOM(`<title>${title}</title><body>${body}</body>`, { url, runScripts: 'outside-only', pretendToBeVisual: true });
  const w = dom.window, store = { ffaOn: Object.fromEntries([].concat(on).map((k) => [k, true])), ffaCfg: cfg, ffaDays: days };
  let now = new Date(at).getTime(); const Real = w.Date;
  w.Date = class extends Real { constructor(...a) { super(...(a.length ? a : [now])); } static now() { return now; } };
  const every = [], later = [];
  w.setInterval = (f) => every.push(f); w.setTimeout = (f, ms) => later.push([f, ms]); w.clearInterval = () => {};
  w.HTMLMediaElement.prototype.pause = function () {};
  w.chrome = { storage: { local: { get: async () => structuredClone(store), set: async (o) => Object.assign(store, structuredClone(o)) } } };
  w.chrome.runtime = { sendMessage: async () => null };
  w.eval(src('core.js') + src('content.js') + src('pull_core.js') + src('pull.js'));
  await flush();
  const d = w.document;
  return {
    w, d, store, later,
    text: () => d.getElementById('ffa-card')?.textContent || '',
    bar: () => d.getElementById('ffa-bar')?.textContent || '',
    css: () => d.getElementById('ffa-style')?.textContent || '',
    click: async (label) => { [...d.querySelectorAll('#ffa-card button')].find((b) => b.textContent === label).click(); await flush(); },
    type: (v) => (d.querySelector('#ffa-card textarea').value = v),
    seconds: async (n, step = 1) => { for (let i = 0; i < n; i++) { now += step * 1000; if (every[1]) { every[1](); await flush(); } } },
    skip: (s) => (now += s * 1000),
    nav: async (p) => { w.history.pushState({}, '', p); every[0](); await flush(); },
    alt: async (code) => { w.dispatchEvent(new w.KeyboardEvent('keydown', { altKey: true, code })); await flush(); },
  };
}
const NIGHT = '2027-01-02T02:00:00';
const video = (p, extra = {}) => { const v = p.d.querySelector('video'); Object.defineProperty(v, 'paused', { value: false, configurable: true }); return v; };
const today = FFA.day(new Date('2027-01-02T14:00:00'));

const tests = {
  pull: async () => {
    const p = await page({ on: 'pull', title: '비밀 제목' });
    p.w.ffaPullTick(); await flush(); p.skip(3600); p.w.ffaPullTick(); await flush();
    const box = p.d.getElementById('ffa-pull'); assert(box.textContent.includes('붙들려'));
    [...box.querySelectorAll('button')][0].click(); await flush();
    assert.equal(p.store.ffaPull.samples[0].y, 1); assert(!JSON.stringify(p.store.ffaPull).includes('비밀'));
    assert(!JSON.stringify(p.store.ffaPull).includes('youtube.com'));
  },
  pullImage: async () => assert.equal((await page({ on: 'pullImage' })).d.getElementById('ffa-pull'), null),
  pullVeil: async () => {
    const PULL = require(path.join(dir, 'pull_core.js'));
    // 특징 0번이 큰 그림에만 ‘예’: 자극 점수로는 못 가르고, 내 그림 모델은 가려야 함
    const vec = (k) => PULL.shrink(Array.from({ length: 128 }, (_, i) => (i === k ? 1 : 0.01)));
    const samples = Array.from({ length: 240 }, (_, i) => ({ t: i * 1000, src: 'ask', y: i % 3 ? 0 : 1, f: { img: 0.5 }, vis: vec(i % 3 ? 1 : 2) }));
    const v = PULL.visual(samples);
    assert(v.use && v.auc > 0.9 && v.generic === 0.5);
    assert(PULL.predict(v.model, { f: {}, vis: vec(2) }) >= v.threshold);
    assert(PULL.predict(v.model, { f: {}, vis: vec(1) }) < v.threshold);
    assert.equal(PULL.visual(samples.slice(0, 50)).use, false);
    assert.equal((await page({ on: 'pullVeil' })).d.querySelector('[data-ffa-pick]'), null);
  },
  pullPractice: async () => {
    const p = await page({ on: ['pull', 'pullPractice'] });
    for (let i = 0; i < 50; i++) { p.skip(1); p.w.ffaPullTick(); await flush(); }
    const box = p.d.getElementById('ffa-pull'); assert(box.textContent.includes('찾던 것'));
    [...box.querySelectorAll('button')].find((b) => b.textContent === '아니에요').click(); await flush();
    assert.equal(p.store.ffaPull.samples[0].src, 'overlay');
  },
  // 멈춤 창 쪽 기능은 pull.js 가 맡고, 여기서는 켜도 화면이 그대로인지만 봅니다.
  smartAsk: async () => assert.equal((await page({ on: 'smartAsk' })).text(), ''),
  weekSwap: async () => assert.equal((await page({ on: 'weekSwap' })).css(), ''),
  pauseCompare: async () => assert.equal((await page({ on: 'pauseCompare' })).text(), ''),
  veilStrong: async () => assert.equal((await page({ on: 'veilStrong' })).css(), ''),
  calmTitles: async () => { const p = await page({ on: 'calmTitles', body: '<a id="video-title">🔥 SHOCKING 결말!!!</a>' }); assert.equal(p.d.getElementById('video-title').textContent, 'Shocking 결말'); },
  grayThumbs: async () => assert((await page({ on: 'grayThumbs' })).css().includes('grayscale(1)')),
  blurThumbs: async () => assert((await page({ on: 'blurThumbs' })).css().includes(':hover')),
  hideCounts: async () => assert((await page({ on: 'hideCounts' })).css().includes('visibility:hidden')),
  quietBadge: async () => assert.equal((await page({ on: 'quietBadge', title: '(12) YouTube' })).d.title, 'YouTube'),
  volumeCap: async () => { const p = await page({ on: 'volumeCap', body: '<video></video>' }); assert.equal(p.d.querySelector('video').volume, 0.6); },
  fadeColor: async () => assert.equal((await page({ on: 'fadeColor', at: '2027-01-02T00:30:00' })).d.documentElement.style.filter, 'saturate(0.76)'),
  slowScroll: async () => { const p = await page({ on: 'slowScroll', at: NIGHT }); const e = new p.w.WheelEvent('wheel', { deltaY: 100, cancelable: true }); p.w.dispatchEvent(e); assert(e.defaultPrevented); assert.equal(p.later.at(-1)[1], 100); },
  nightNote: async () => assert((await page({ on: 'nightNote', at: NIGHT })).bar().includes('아침에')),
  sleepLeft: async () => assert((await page({ on: 'sleepLeft', at: NIGHT })).bar().includes('5시간')),
  nightAudio: async () => assert((await page({ on: 'nightAudio', at: NIGHT })).css().includes('brightness(.08)')),
  riskHours: async () => { const p = await page({ on: 'riskHours', cfg: { riskFrom: 13, riskTo: 15 } }); assert.equal(p.d.documentElement.style.filter, 'grayscale(1)'); },
  askWhy: async () => { const p = await page({ on: 'askWhy', url: 'https://www.youtube.com/shorts/a' }); p.type('쉬려고'); await p.click('계속'); assert.equal(p.store.ffaNotes[0].text, '쉬려고'); },
  mood: async () => { const p = await page({ on: 'mood' }); await p.click('피곤'); assert(p.text().includes('눈 감고')); },
  wait90: async () => { const p = await page({ on: 'wait90', url: 'https://www.youtube.com/' }); assert(p.d.querySelector('#ffa-card button').disabled); },
  selfNote: async () => assert((await page({ on: 'selfNote', cfg: { note: '자고 내일 보자' } })).text().includes('자고 내일 보자')),
  homeConfirm: async () => { const p = await page({ on: 'homeConfirm', url: 'https://www.youtube.com/' }); await p.click('볼게요'); assert.equal(p.text(), ''); },
  shortsBreak: async () => { const p = await page({ on: 'shortsBreak', url: 'https://www.youtube.com/shorts/a' }); await p.nav('/shorts/b'); assert.equal(p.text(), ''); await p.nav('/shorts/c'); assert(p.text().includes('3개')); },
  idleDim: async () => { const p = await page({ on: 'idleDim' }); await p.seconds(1, 601); assert.equal(p.d.documentElement.style.filter, 'brightness(0.35)'); },
  idleAsk: async () => { const p = await page({ on: 'idleAsk', body: '<video></video>' }); video(p); await p.seconds(1, 601); assert(p.text().includes('한 문장')); },
  stopHint: async () => { const p = await page({ on: 'stopHint' }); await p.seconds(1800); assert(p.bar().includes('30분')); },
  mission: async () => { const p = await page({ on: 'mission' }); await p.seconds(1200); assert(p.text().includes('2분만')); },
  rotateBreak: async () => { const p = await page({ on: 'rotateBreak' }); await p.seconds(1200); assert(p.text().includes('물 한 잔')); await p.click('계속'); await p.seconds(1200); assert(p.text().includes('20초')); },
  memoUnlock: async () => { const p = await page({ on: 'memoUnlock', cfg: { limit: 15 }, days: { [today]: { date: today, sec: 899, notes: 0 } } }); await p.seconds(1); p.type('a\nb\nc'); await p.click('10분 더'); await p.seconds(5); assert.equal(p.text(), ''); assert.equal(p.store.ffaNotes[0].kind, 'memo'); },
  taper: async () => { const p = await page({ on: 'taper', cfg: { limit: 60, taperStart: 'Wed Dec 23 2026' }, days: { [today]: { date: today, sec: 1799, notes: 0 } } }); await p.seconds(1); assert(p.text().includes('30분')); },
  curiosity: async () => { const p = await page({ on: 'curiosity', title: '궁금한 영상' }); await p.alt('KeyS'); assert.equal(p.store.ffaNotes[0].text, '궁금한 영상'); },
  learned: async () => { const p = await page({ on: 'learned' }); await p.alt('KeyL'); p.type('배움'); await p.click('저장'); assert.equal(p.store.ffaNotes[0].kind, 'learned'); },
  ideaDump: async () => { const p = await page({ on: 'ideaDump' }); await p.alt('KeyI'); p.type('생각'); await p.click('저장'); assert.equal(p.store.ffaNotes[0].kind, 'idea'); },
  lectureAction: async () => { const p = await page({ on: 'lectureAction', title: '블렌더 강의' }); p.type('단축키'); await p.click('계속'); assert.equal(p.store.ffaNotes[0].kind, 'action'); },
  inOut: async () => assert((await page({ on: 'inOut' })).bar().includes('0분 봤고')),
  week: async () => {
    const dom = new JSDOM(src('options.html').replace(/<script.*?<\/script>/g, ''), { runScripts: 'outside-only' });
    dom.window.chrome = { storage: { local: { get: async () => ({ ffaOn: { week: true }, ffaDays: { a: { date: 'a', sec: 120 } } }), set: async () => {} } } };
    dom.window.eval(src('core.js') + src('options.js')); await flush();
    assert.equal(dom.window.document.getElementById('week').textContent, 'a · 2분');
    assert.equal(dom.window.document.querySelectorAll('#list input').length, FFA.list.length);
  },
  offToday: async () => { const p = await page({ on: 'grayThumbs', cfg: { offDate: today } }); assert.equal(p.css(), ''); },
};

(async () => {
  assert.deepEqual(Object.keys(tests).sort(), FFA.list.map((f) => f[0]).sort());
  const off = await page({ on: [] }); assert.equal(off.d.body.innerHTML, ''); assert.equal(off.d.documentElement.style.filter, '');
  const failed = [];
  for (const [id, t] of Object.entries(tests)) { try { await t(); } catch (e) { failed.push(id + ': ' + e.message.split('\n')[0]); } }
  console.log(`${FFA.list.length - failed.length}/${FFA.list.length} passed`);
  if (failed.length) { console.log(failed.join('\n')); process.exit(1); }
})();
