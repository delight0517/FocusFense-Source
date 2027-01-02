// node mobile/test/path_core_test.cjs
const assert = require('assert'), path = require('path');
const P = require(path.join(__dirname, '../assets/browser_extensions/focus_addons/path_core.js'));

assert.equal(P.host('https://www.youtube.com/watch?v=secret'), 'youtube.com');
assert.equal(P.host('chrome://settings'), '');

let id = 0;
const visits = [];
const go = (t0, hosts) => hosts.forEach((h, i) => { id++; visits.push({ t: t0 + i * 60000, url: `https://${h}/p`, transition: i ? 'link' : 'typed', id: String(id), ref: i ? String(id - 1) : '0' }); });
const base = new Date('2027-01-01T10:00:00').getTime(), H = 3600000;
for (let i = 0; i < 20; i++) {
  go(base + i * 6 * H, ['search.com', 'blog.com', 'docs.com']);   // 돌아서 도착
  go(base + (i * 6 + 2) * H, ['search.com', 'docs.com']);          // 바로 도착
  go(base + (i * 6 + 4) * H, ['search.com', 'video.com', 'feed.com']); // 흘러감
}
const list = P.trips(visits);
assert.equal(list.length, 60);
assert.deepEqual(list[0].path, ['search.com', 'blog.com', 'docs.com']);

const marks = { 'docs.com': 'goal' };
const labeled = P.label(list, marks);
assert.equal(labeled.filter((t) => t.ok).length, 40);
const sk = P.skeleton(labeled, marks);
const load = (a, b) => sk.edges.get(P.key(a, b)).load;
assert(load('search.com', 'docs.com') > 0);
assert.equal(load('search.com', 'blog.com'), 0); // 돌아가는 길은 뼈대에서 빠짐
const cuts = sk.cuts.map((e) => P.key(e.a, e.b));
assert(cuts.includes('search.com > video.com') && cuts.includes('video.com > feed.com'));
assert(!cuts.includes('search.com > blog.com')); // 도착에 쓰인 길은 벽 후보가 아님

const s = P.score(labeled, marks);
assert.equal(s.mine.drift.hit, s.mine.drift.n);
assert.equal(s.mine.arrived.hit, 0);

// 직접 답은 도착지 표시보다 먼저
assert.equal(P.label([list[2]], marks, { [list[2].t]: 'rest' })[0].ok, true);
assert.equal(P.label([list[0]], marks, { [list[0].t]: 'pulled' })[0].ok, false);
const answers = Object.fromEntries(labeled.map((t) => [t.t, t.ok ? 'found' : 'pulled']));
assert.equal(P.learn(list, {}).use, false);
assert.equal(P.learn(list, answers).use, true);
const n = P.scoreNext(labeled);
assert(n.top1 / n.n > n.base / n.n);
assert(n.said > 0 && n.right / n.said >= 0.7);
assert.equal(P.predict(P.model(labeled), [P.S, 'search.com', 'video.com'], base)[0][0], 'feed.com');
const packed = P.pack(labeled, marks);
assert.deepEqual(P.advise(packed, [P.S, 'search.com', 'video.com'], base).instead, 'docs.com'); // 흘러갈 곳 대신 도착지
assert.equal(P.advise(packed, [P.S, 'never.com'], base), null); // 모르면 말하지 않음
console.log('path_core ok', s, n);
