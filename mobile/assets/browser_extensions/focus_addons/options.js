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
      await chrome.storage.local.set({ ffaOn: on, ffaCfg: cfg });
    };
  }
  for (const id of ['wake', 'riskFrom', 'riskTo', 'limit', 'note']) {
    const input = document.getElementById(id);
    input.value = cfg[id];
    input.onchange = () => { cfg[id] = input.value; chrome.storage.local.set({ ffaCfg: cfg }); };
  }
  const kinds = { why: '연 이유', action: '해 볼 것', idle: '한 문장', memo: '세 줄', later: '나중에 보기', learned: '배운 점', idea: '생각' };
  for (const n of (s.ffaNotes || []).slice(-50).reverse()) el('li', `[${kinds[n.kind] || n.kind}] ${n.text}`, document.getElementById('notes'));
  if (on.week) for (const d of Object.values(s.ffaDays || {}).slice(-7).reverse()) el('li', `${d.date} · ${Math.round(d.sec / 60)}분`, document.getElementById('week'));
})();
