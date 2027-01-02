// node mobile/test/focus_addons_rank_test.cjs  (jsdom 없이 계산만 확인)
const assert = require('assert'), path = require('path');
const dir = path.join(__dirname, '../assets/browser_extensions/focus_addons/');
const FFA = require(dir + 'core.js'), P = require(dir + 'pull_core.js');
global.FFA = FFA;
const list = '9-18 과제 https://a.example/x\n22-2 일기 쓰기\n책 읽기';
assert.deepEqual([FFA.todoFor(list, 10).name, FFA.todoFor(list, 10).url], ['과제', 'https://a.example/x']);
assert.equal(FFA.todoFor(list, 23).name, '일기 쓰기');
assert.equal(FFA.todoFor(list, 20).name, '책 읽기');
assert.equal(FFA.todoFor('', 10), null);
assert.equal(FFA.todoFor('https://b.example', 3).url, 'https://b.example');
const zero = Object.fromEntries(P.NUM.map((k) => [k, 0]));
const n = P.NUM.length + P.BINS + P.VIS;
const m = { mean: new Array(n).fill(0), sd: new Array(n).fill(1), w: new Array(n).fill(0), b: 0 };
m.w[P.NUM.indexOf('back')] = 1; m.w[P.NUM.indexOf('dwell')] = 0.1;
assert.equal(P.why(m, { f: { ...zero, back: 5, dwell: 3 } }), '되올림이 잦아서');
assert.equal(P.why(m, { f: zero }), '지금까지의 답과 비슷한 순간이라서');
console.log('rank features passed');
