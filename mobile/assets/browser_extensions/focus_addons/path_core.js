// 내 이동길 지도 계산. 화면·저장소를 건드리지 않고, 사이트 이름(호스트)만 다룹니다.
var PATHS = (() => {
  const S = '(시작)';
  const GAP = 30 * 60000;
  const key = (a, b) => a + ' > ' + b;
  const FRESH = new Set(['typed', 'auto_bookmark', 'keyword', 'keyword_generated', 'start_page']);
  const host = (u) => { try { const x = new URL(u); return /^https?:$/.test(x.protocol) ? x.hostname.replace(/^www\./, '') : ''; } catch { return ''; } };

  // visits: [{t, url, transition, id, ref}] → 한 번의 이동(트립)들
  function trips(visits) {
    const out = [], byVisit = new Map();
    let last = null;
    for (const v of [...visits].sort((a, b) => a.t - b.t)) {
      const h = host(v.url);
      if (!h || v.transition === 'auto_subframe' || v.transition === 'reload') continue;
      let trip = byVisit.get(v.ref);
      if (!trip && last && v.t - last.end < GAP && !FRESH.has(v.transition)) trip = last;
      if (!trip || v.t - trip.end >= GAP) { trip = { t: v.t, end: v.t, path: [] }; out.push(trip); }
      trip.end = v.t;
      if (trip.path[trip.path.length - 1] !== h) trip.path.push(h);
      byVisit.set(v.id, trip);
      last = trip;
    }
    return out;
  }

  // 도착했는가: 직접 답한 것이 먼저, 그다음 배운 모델, 마지막으로 도착지 표시
  const ANSWER = { found: 1, rest: 1, pulled: 0 };
  const isGoal = (marks, h) => marks[h] === 'goal' || marks[h] === 'rest';
  const feats = (trip) => {
    const h = new Date(trip.t).getHours();
    return ['bias', 'h' + Math.floor(h / 4), ...trip.path.slice(0, 3).map((x, i) => i + ':' + x), ...new Set(trip.path.map((x) => 'has:' + x))];
  };
  const sig = (z) => 1 / (1 + Math.exp(-z));
  const predict = (w, trip) => sig(feats(trip).reduce((a, f) => a + (w[f] || 0), 0));
  function train(rows, epochs = 200, lr = 0.1, l2 = 0.01) {
    const w = {};
    for (let e = 0; e < epochs; e++) for (const r of rows) {
      const err = r.y - predict(w, r.trip);
      for (const f of feats(r.trip)) w[f] = (w[f] || 0) + lr * (err - l2 * (w[f] || 0));
    }
    return w;
  }
  // 답 30개부터, 뒤쪽 1/4에서 ‘많은 쪽 찍기’보다 나을 때만 씁니다.
  function learn(list, answers) {
    const rows = list.filter((t) => t.t in Object(answers)).map((trip) => ({ trip, y: ANSWER[answers[trip.t]] }));
    const out = { n: rows.length, use: false, w: null };
    if (rows.length < 30) return out;
    const cut = Math.floor(rows.length * 0.75), tr = rows.slice(0, cut), te = rows.slice(cut);
    const w = train(tr), major = tr.reduce((a, r) => a + r.y, 0) / tr.length >= 0.5 ? 1 : 0;
    out.model = te.filter((r) => (predict(w, r.trip) >= 0.5 ? 1 : 0) === r.y).length / te.length;
    out.base = te.filter((r) => major === r.y).length / te.length;
    out.use = out.model > out.base;
    if (out.use) out.w = train(rows);
    return out;
  }
  function label(list, marks, answers = {}, model = null) {
    return list.map((t) => {
      const goalAt = t.path.map((h, i) => (isGoal(marks, h) ? i : -1)).filter((i) => i >= 0).pop() ?? -1;
      let ok;
      if (t.t in answers) ok = !!ANSWER[answers[t.t]];
      else if (model?.use) ok = predict(model.w, t) >= 0.5;
      else ok = goalAt >= 0;
      // 쓸모 있는 부분은 마지막 도착지까지. 표시가 없는데 도착했다고 답했으면 끝까지.
      return { ...t, ok, end_i: ok ? (goalAt >= 0 ? goalAt : t.path.length - 1) : -1 };
    });
  }

  function graph(list) {
    const edges = new Map(), nodes = new Map();
    for (const t of list) {
      const seen = new Set();
      [S, ...t.path].forEach((h, i, p) => {
        if (h !== S) { const n = nodes.get(h) || { visits: 0, trips: 0, ok: 0 }; n.visits++; if (!seen.has(h)) { n.trips++; n.ok += t.ok ? 1 : 0; seen.add(h); } nodes.set(h, n); }
        if (!i) return;
        const k = key(p[i - 1], h), e = edges.get(k) || { a: p[i - 1], b: h, n: 0, useful: 0, load: 0 };
        e.n++;
        if (t.ok && i - 1 <= t.end_i) e.useful++;
        edges.set(k, e);
      });
    }
    return { edges, nodes };
  }

  function shortest(adj, from, to) {
    const dist = new Map([[from, 0]]), prev = new Map(), done = new Set();
    for (;;) {
      let u = null;
      for (const [n, d] of dist) if (!done.has(n) && (u === null || d < dist.get(u))) u = n;
      if (u === null) return null;
      if (u === to) break;
      done.add(u);
      for (const e of adj.get(u) || []) {
        const d = dist.get(u) + e.cost;
        if (d < (dist.get(e.b) ?? Infinity)) { dist.set(e.b, d); prev.set(e.b, e); }
      }
    }
    const path = [];
    for (let n = to; n !== from; n = prev.get(n).a) path.unshift(prev.get(n));
    return path;
  }

  // 뼈대 찾기: 하중 = 도착한 이동 수. 하중이 실린 길은 굵어져 더 싸지고, 아닌 길은 가늘어집니다
  // (점균 Physarum 식 되먹임). 목적지에 닿을 확률이 낮은 곳을 지나는 길은 더 비쌉니다.
  function skeleton(list, marks, rounds = 20) {
    const { edges, nodes } = graph(list);
    const demand = new Map();
    for (const t of list) if (t.ok && t.end_i >= 0) demand.set(t.path[t.end_i], (demand.get(t.path[t.end_i]) || 0) + 1);
    const p = (h) => { const n = nodes.get(h); return (n.ok + 1) / (n.trips + 2); };
    let thick = new Map([...edges].map(([k, e]) => [k, e.useful]));
    for (let r = 0; r < rounds; r++) {
      const adj = new Map();
      for (const [k, e] of edges) if (e.useful) (adj.get(e.a) || adj.set(e.a, []).get(e.a)).push({ ...e, k, cost: 1 / ((thick.get(k) + 0.01) * p(e.b)) });
      const flow = new Map();
      for (const [goal, n] of demand) for (const e of shortest(adj, S, goal) || []) flow.set(e.k, (flow.get(e.k) || 0) + n);
      thick = new Map([...thick].map(([k, d]) => [k, 0.6 * d + 0.4 * (flow.get(k) || 0)]));
    }
    for (const [k, e] of edges) e.load = thick.get(k) < 0.5 ? 0 : thick.get(k);
    // 벽 후보: 하중이 없고, 3번 넘게 지났고, 지난 뒤 도착이 드물고, 도착지로 가는 길이 아닌 것
    const cuts = [...edges.values()]
      .filter((e) => !e.load && e.n >= 3 && e.useful / e.n < 0.3 && !isGoal(marks, e.b))
      .sort((a, b) => (b.n - b.useful) - (a.n - a.useful));
    return { edges, nodes, cuts };
  }

  // 채점: 앞 70%로 벽을 정하고 뒤 30%에서 확인. 단순 규칙 = 도착지가 아닌 곳 중 많이 간 길부터 같은 수만큼 막기
  function score(list, marks) {
    const cut = Math.floor(list.length * 0.7), tr = list.slice(0, cut), te = list.slice(cut);
    const mine = skeleton(tr, marks).cuts.map((e) => key(e.a, e.b));
    const plain = [...graph(tr).edges.values()].filter((e) => !isGoal(marks, e.b)).sort((a, b) => b.n - a.n).slice(0, mine.length).map((e) => key(e.a, e.b));
    const hits = (walls, ok) => {
      const set = new Set(walls), some = te.filter((t) => t.ok === ok);
      return { n: some.length, hit: some.filter((t) => [S, ...t.path].some((h, i, q) => i && set.has(key(q[i - 1], h)))).length };
    };
    return { walls: mine.length, test: te.length, mine: { drift: hits(mine, false), arrived: hits(mine, true) }, plain: { drift: hits(plain, false), arrived: hits(plain, true) } };
  }

  return { S, key, host, trips, label, learn, graph, skeleton, score };
})();
if (typeof module !== 'undefined') module.exports = PATHS;
