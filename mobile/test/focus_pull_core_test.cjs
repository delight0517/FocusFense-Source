// node mobile/test/focus_pull_core_test.cjs
const assert = require('assert'), path = require('path');
const P = require(path.join(__dirname, '../assets/browser_extensions/focus_addons/pull_core.js'));
let seed = 7; const rnd = () => (seed = (seed * 48271) % 2147483647) / 2147483647;
const make = (n, signal) => [...Array(n)].map((_, i) => {
  const f = Object.fromEntries(P.NUM.map((k) => [k, rnd()]));
  const y = signal ? +(f.back + f.gazeHold + rnd() * 0.4 > 1.2) : +(rnd() > 0.6);
  return { t: 1.8e12 + i * 3600000, y, src: 'ask', f, text: P.textBins('제목 ' + i) };
});
assert.equal(P.evaluate(make(50, true)).ready, false);
const good = P.evaluate(make(300, true)); assert(good.ready && good.useModel && good.auc.model > 0.85, JSON.stringify(good));
const noise = P.evaluate(make(300, false)); assert(noise.ready && !noise.useModel, JSON.stringify(noise));
assert.equal(P.auc([3, 2, 1], [1, 0, 0]), 1);
const pts = [0, 1, 2].flatMap((a) => [0, 1, 2].map((b) => ({ g: [a / 10, b / 10], x: 100 + 500 * a, y: 50 + 300 * b })));
const at = P.gazeAt(P.gazeFit(pts), [0.15, 0.05]); assert(Math.abs(at.x - 850) < 40 && Math.abs(at.y - 200) < 30, JSON.stringify(at));
const v = new DataView(new Uint8Array([0x10, 72, 0, 4, 0, 4]).buffer);
assert.deepEqual(P.parseHr(v), { hr: 72, rr: [1000, 1000] });
console.log('pull core passed', good.auc);
