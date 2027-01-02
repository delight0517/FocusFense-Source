(async () => {
  const s = await chrome.storage.local.get(['ffaOn', 'ffaCfg', 'ffaDays', 'ffaNotes']);
  const on = s.ffaOn || {}, today = FFA.day(new Date());
  const cfg = { wake: 7, riskFrom: 23, riskTo: 2, limit: 60, note: '', taperStart: new Date().toDateString(), ...s.ffaCfg };
  const el = (tag, text, parent) => { const e = document.createElement(tag); if (text) e.textContent = text; parent.append(e); return e; };
  const list = document.getElementById('list');
  let group = '';
  for (const [id, g, text] of FFA.list) {
    if (g !== group) el('h3', (group = g), list);
    const label = el('label', '', list), box = el('input', '', label);
    box.type = 'checkbox'; box.id = id;
    box.checked = id === 'offToday' ? cfg.offDate === today : !!on[id];
    label.append(' ' + text);
    box.onchange = async () => {
      if (id === 'offToday') cfg.offDate = box.checked ? today : '';
      else on[id] = box.checked;
      if (id === 'taper' && box.checked) cfg.taperStart = new Date().toDateString();
      if (id === 'weekSwap' && box.checked) cfg.swapStart = new Date().toDateString();
      await chrome.storage.local.set({ ffaOn: on, ffaCfg: cfg });
    };
  }
  for (const id of ['wake', 'riskFrom', 'riskTo', 'limit', 'note', 'todo']) {
    const input = document.getElementById(id);
    input.value = cfg[id] ?? '';
    input.onchange = () => { cfg[id] = input.value; chrome.storage.local.set({ ffaCfg: cfg }); };
  }
  // 설치 점검: 실제로 도는지 하나씩 확인합니다.
  const check = document.getElementById('check');
  if (check) check.onclick = async () => {
    const out = document.getElementById('checks');
    out.textContent = '';
    const row = (name, ok, hint) => el('li', `${ok ? '됨' : '안 됨'} · ${name}${ok ? '' : ' — ' + hint}`, out);
    const now = Date.now();
    const { ffaOn = {}, ffaAlive = 0, ffaSense } = await chrome.storage.local.get(['ffaOn', 'ffaAlive', 'ffaSense']);
    row('끌림 알아채기 켜짐', !!ffaOn.pull, '위에서 켜세요');
    row('YouTube·Instagram에서 신호 모으기(최근 10분)', now - ffaAlive < 600000, '켠 뒤 YouTube 탭을 새로고침하고 1분 보세요');
    const live = ffaSense && now - ffaSense.at < 5000;
    row('카메라 시선(선택)', !!(live && ffaSense.gaze), '센서 창에서 카메라를 켜고 점을 맞추세요');
    row('심박계(선택)', !!(live && ffaSense.hasHr), '센서 창에서 연결하세요');
    row('이동길 지도 권한(선택)', !!(await chrome.permissions?.contains({ permissions: ['history', 'webNavigation'] })), '지도 창에서 허용하세요');
    const wait = el('li', '그림 점수 AI 확인 중…', out);
    const r = await chrome.runtime.sendMessage({ ffa: 'score', urls: ['https://i.ytimg.com/vi/jNQXAC9IVRw/default.jpg'] }).catch(() => null);
    wait.remove();
    row('그림 점수 AI', !!r?.ok, '인터넷 연결을 확인하고 확장을 새로고침하세요');
  };
  const swapLine = document.getElementById('swap');
  if (swapLine && on.weekSwap) {
    const { ffaSwap } = await chrome.storage.local.get('ffaSwap');
    const r = FFA.swapSummary(ffaSwap);
    const now = FFA.offWeek(cfg.swapStart, new Date().toDateString()) ? '끈 주' : '켠 주';
    swapLine.textContent = `번갈아 비교: 이번 주는 ${now}. 켠 주 하루 평균 ${r.on.min}분(${r.on.days}일), 끈 주 ${r.off.min}분(${r.off.days}일). 양쪽 14일씩 모이기 전에는 참고만 하세요.`;
  }
  const status = document.getElementById('pullStatus');
  if (status && typeof PULL !== 'undefined') {
    const { ffaPull } = await chrome.storage.local.get('ffaPull');
    const e = PULL.evaluate(ffaPull?.samples || []);
    const lines = [`답한 순간 ${e.n}/200, ‘예’ ${e.pos}/50`];
    if (e.ready) lines.push(`구분 점수(AUC) 내 모델 ${e.auc.model.toFixed(2)}, 머문 시간 ${e.auc.dwell.toFixed(2)}, 시각 ${e.auc.hour.toFixed(2)}, 직전 답 ${e.auc.past.toFixed(2)}`, e.useModel ? '내 모델을 씁니다.' : '아직 단순 규칙보다 낫지 않아 45초 규칙을 씁니다.');
    else lines.push('모이기 전에는 채점하지 않아요.');
    const stay = (shown) => { const a = (ffaPull?.events || []).filter((x) => x.shown === shown); return a.length ? `${Math.round(a.reduce((s, x) => s + x.stay, 0) / a.length)}초(${a.length}번)` : '없음'; };
    const v = PULL.visual(ffaPull?.samples || []);
    if (v.ready) lines.push(`그림만 보고 맞히기(AUC): 내 그림 모델 ${v.auc.toFixed(2)}, 누구에게나 같은 자극 점수 ${v.generic.toFixed(2)}. ` + (v.use ? '내 그림 모델을 씁니다.' : '아직 낫지 않아 쓰지 않습니다.'));
    const clicks = (k) => (ffaPull?.events || []).filter((x) => x.veil === k).length;
    if (clicks('veiled') + clicks('open')) lines.push(`후보 썸네일을 누른 수: 가린 것 ${clicks('veiled')}, 안 가린 것 ${clicks('open')} (가린 쪽이 더 많으면 끄세요)`);
    const names = { ask: '질문', breath: '10초 숨', close: '바로 닫기' };
    const byStyle = Object.entries(names).map(([k, n]) => { const a = (ffaPull?.events || []).filter((x) => x.shown && x.style === k); return a.length ? `${n} ${Math.round(a.reduce((s, x) => s + x.stay, 0) / a.length)}초(${a.length}번)` : ''; }).filter(Boolean);
    if (byStyle.length > 1) lines.push(`방식별 그 뒤 머문 시간: ${byStyle.join(', ')} (짧을수록 잘 들은 것, 수십 번 모이기 전에는 참고만)`);
    lines.push(`그 뒤 머문 시간: 멈춤 창 ${stay(true)}, 안 띄움 ${stay(false)}`);
    status.style.whiteSpace = 'pre-line';
    status.textContent = lines.join('\n');
    document.getElementById('pullDelete').onclick = async () => { await chrome.storage.local.remove(['ffaPull', 'ffaSense']); await caches?.delete?.('ffa-model'); status.textContent = '지웠어요.'; };
  }
  const kinds = { why: '연 이유', action: '해 볼 것', idle: '한 문장', memo: '세 줄', later: '나중에 보기', learned: '배운 점', idea: '생각' };
  for (const n of (s.ffaNotes || []).slice(-50).reverse()) el('li', `[${kinds[n.kind] || n.kind}] ${n.text}`, document.getElementById('notes'));
  if (on.week) for (const d of Object.values(s.ffaDays || {}).slice(-7).reverse()) el('li', `${d.date} · ${Math.round(d.sec / 60)}분`, document.getElementById('week'));
})();
