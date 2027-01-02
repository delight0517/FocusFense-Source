(() => {
  const $ = (id) => document.getElementById(id);
  const el = (tag, text, parent) => { const e = document.createElement(tag); if (text) e.textContent = text; parent.append(e); return e; };
  const svg = (tag, attrs, parent) => { const e = document.createElementNS('http://www.w3.org/2000/svg', tag); for (const [k, v] of Object.entries(attrs)) e.setAttribute(k, v); parent.append(e); return e; };
  let list = [], data = { marks: {}, answers: {}, walls: [] };
  const save = () => chrome.storage.local.set({ ffaPath: data });

  async function history() {
    const startTime = Date.now() - 14 * 864e5;
    const items = await chrome.history.search({ text: '', startTime, maxResults: 3000 });
    const visits = [];
    for (const it of items) for (const v of await chrome.history.getVisits({ url: it.url }))
      if (v.visitTime >= startTime) visits.push({ t: Math.round(v.visitTime), url: it.url, transition: v.transition, id: v.visitId, ref: v.referringVisitId });
    return visits;
  }

  function map(sk) {
    const m = $('map'); m.textContent = '';
    const top = new Set([...sk.nodes].sort((a, b) => b[1].visits - a[1].visits).slice(0, 24).map(([h]) => h));
    for (const h of Object.keys(data.marks)) if (data.marks[h] !== 'through' && sk.nodes.has(h)) top.add(h);
    const edges = [...sk.edges.values()].filter((e) => (e.a === PATHS.S || top.has(e.a)) && top.has(e.b));
    const depth = new Map([[PATHS.S, 0]]);
    for (let d = 0; d < 4; d++) for (const e of edges) if (depth.get(e.a) === d && !depth.has(e.b)) depth.set(e.b, d + 1);
    for (const h of top) if (!depth.has(h)) depth.set(h, 4);
    const cols = new Map();
    for (const [h, d] of depth) (cols.get(d) || cols.set(d, []).get(d)).push(h);
    const pos = new Map(), wide = Math.max(1, ...cols.keys());
    for (const [d, hs] of cols) hs.forEach((h, i) => pos.set(h, [40 + (d * 720) / wide, ((i + 1) * 480) / (hs.length + 1)]));
    const max = Math.max(1, ...edges.map((e) => e.n)), walls = new Set(data.walls), cuts = new Set(sk.cuts.map((e) => PATHS.key(e.a, e.b)));
    for (const e of edges) {
      const [x1, y1] = pos.get(e.a), [x2, y2] = pos.get(e.b), k = PATHS.key(e.a, e.b), mid = (x1 + x2) / 2, bend = x2 <= x1 ? 40 : 0;
      svg('path', { d: `M${x1},${y1} C${mid},${y1 - bend} ${mid},${y2 - bend} ${x2},${y2}`, 'stroke-width': 1 + (6 * e.n) / max, class: (walls.has(k) ? 'wall ' : '') + (e.load ? 'load' : cuts.has(k) ? 'cut' : '') }, m);
    }
    for (const [h, [x, y]] of pos) {
      svg('circle', { cx: x, cy: y, r: 5, class: data.marks[h] === 'goal' || data.marks[h] === 'rest' ? 'goal' : '' }, m);
      svg('text', { x: x + 8, y: y + 4 }, m).textContent = h;
    }
    m.removeAttribute('hidden');
  }

  function choose(parent, options, current, pick) {
    for (const [value, text] of options) {
      const b = el('button', text, parent);
      b.className = current === value ? 'on' : '';
      b.onclick = async () => { pick(current === value ? null : value); await save(); render(); };
    }
  }

  function render() {
    const model = PATHS.learn(list, data.answers);
    const labeled = PATHS.label(list, data.marks, data.answers, model);
    const sk = PATHS.skeleton(labeled, data.marks);
    map(sk);
    $('rest').hidden = false; $('after').hidden = false;
    const marked = Object.values(data.marks).some((v) => v === 'goal' || v === 'rest') || Object.keys(data.answers).length;
    $('msg').textContent = marked ? `이동 ${list.length}번, 도착 ${labeled.filter((t) => t.ok).length}번. 초록은 남길 길, 빨간 점선은 덜어 낼 후보입니다.` : '먼저 아래 1번에서 ‘도착지’를 골라 주세요. 그래야 남길 길이 정해집니다.';

    const saved = PATHS.pack(labeled, data.marks), lastTrip = list[list.length - 1];
    const recent = Date.now() - lastTrip.end < 30 * 60000;
    const prefix = [PATHS.S, ...(recent ? lastTrip.path : [])];
    const a = PATHS.advise(saved, prefix, Date.now());
    const usual = saved.goals['h' + Math.floor(new Date().getHours() / 4)] || saved.goals['*'];
    $('next').hidden = false;
    $('advice').textContent = a ? `다음은 ${a.next} 같아요 (${Math.round(a.p * 100)}%).` + (a.instead ? ` 흘러가기 쉬운 곳이라 ${a.instead}를 권해요.` : '') : 'AI가 아직 확신이 없어 다음 곳은 말하지 않아요.' + (usual ? ` 이 시간에 자주 닿던 곳은 ${usual}예요.` : '');
    const n = PATHS.scoreNext(labeled), pct = (x, d) => Math.round((100 * x) / d) + '%';
    $('accuracy').textContent = n.n ? `내 기록 시험(${n.n}걸음): 1순위 적중 ${pct(n.top1, n.n)}, 3순위 안 ${pct(n.top3, n.n)} · 가장 자주 가는 곳 찍기 ${pct(n.base, n.n)}` + (n.said ? ` · 확신할 때만 말하면 ${pct(n.right, n.said)} (전체 걸음의 ${pct(n.said, n.n)}에서 말함)` : ' · 아직 확신 기준을 넘는 걸음이 없어요') : '';
    $('tell').checked = !!data.tell;
    $('tell').onchange = async () => {
      data.tell = $('tell').checked && (await chrome.permissions.request({ permissions: ['webNavigation'] }));
      await save(); render();
    };
    data.next = data.tell ? saved : null;
    save();

    const goals = $('goals'); goals.textContent = ''; $('home').hidden = !marked;
    for (const [h, v] of Object.entries(data.marks)) if (v !== 'through') { const a = el('a', h, goals); a.href = 'https://' + h; goals.append(' · '); }

    const marks = $('marks'); marks.textContent = '';
    for (const [h, n] of [...sk.nodes].sort((a, b) => b[1].visits - a[1].visits).slice(0, 20)) {
      const li = el('li', `${h} (${n.trips}번 거침) `, marks);
      choose(li, [['goal', '도착지'], ['rest', '쉬는 곳'], ['through', '지나가는 곳']], data.marks[h], (v) => { if (v) data.marks[h] = v; else delete data.marks[h]; });
    }

    const walls = $('walls'); walls.textContent = '';
    const shown = new Map(marked ? sk.cuts.slice(0, 12).map((e) => [PATHS.key(e.a, e.b), e]) : []);
    for (const k of data.walls) if (!shown.has(k)) shown.set(k, null);
    for (const [k, e] of shown) {
      const label = el('label', '', el('li', '', walls)), box = el('input', '', label);
      box.type = 'checkbox'; box.checked = data.walls.includes(k);
      label.append(` ${k}` + (e ? ` · ${e.n}번 지남, 그중 도착 ${e.useful}번` : ''));
      box.onchange = async () => {
        if (box.checked) {
          if (!(await chrome.permissions.request({ permissions: ['webNavigation'] }))) { box.checked = false; return; }
          data.walls.push(k);
        } else data.walls = data.walls.filter((w) => w !== k);
        await save(); render();
      };
    }

    const s = marked && list.length >= 20 ? PATHS.score(labeled, data.marks) : null;
    $('score').textContent = s && s.walls ? `시험(뒤쪽 이동 ${s.test}번): 이 방식의 벽은 흘러간 ${s.mine.drift.n}번 중 ${s.mine.drift.hit}번에서 걸리고, 도착한 ${s.mine.arrived.n}번 중 ${s.mine.arrived.hit}번도 막습니다. 많이 간 길부터 막기: ${s.plain.drift.hit}번, ${s.plain.arrived.hit}번.` : '';

    $('ai').textContent = model.n < 30 ? `답 ${model.n}/30. 그 전에는 ‘도착지를 거쳤는가’로만 판단합니다.` : model.use ? `내 답으로 배운 모델을 씁니다 (맞힌 비율 ${Math.round(model.model * 100)}%, 찍기 ${Math.round(model.base * 100)}%).` : '배운 모델이 아직 찍기보다 낫지 않아 쓰지 않습니다.';

    const trips = $('trips'); trips.textContent = '';
    for (const t of list.slice(-15).reverse()) {
      const li = el('li', `${new Date(t.t).toLocaleString('ko-KR', { month: 'numeric', day: 'numeric', hour: 'numeric', minute: '2-digit' })} · ${t.path.slice(0, 8).join(' → ')}${t.path.length > 8 ? ' …' : ''} `, trips);
      choose(li, [['found', '찾던 것'], ['rest', '잘 쉼'], ['pulled', '끌려감']], data.answers[t.t], (v) => { if (v) data.answers[t.t] = v; else delete data.answers[t.t]; });
    }
  }

  $('draw').onclick = async () => {
    if (!(await chrome.permissions.request({ permissions: ['history'] }))) { $('msg').textContent = '방문 기록을 허용해야 지도를 그릴 수 있어요.'; return; }
    $('msg').textContent = '그리는 중…';
    data = { ...data, ...(await chrome.storage.local.get('ffaPath')).ffaPath };
    list = PATHS.trips(await history());
    if (!list.length) { $('msg').textContent = '지난 14일 기록이 없어요.'; return; }
    render();
  };
  $('after').onclick = () => { const on = $('map').classList.toggle('after'); $('after').textContent = on ? '지금 모습 보기' : '덜어 낸 모습 보기'; };
  $('clear').onclick = async () => { data.walls = []; await save(); render(); };
})();
