// 썸네일의 자극 점수만 계산합니다(0~1). 그림은 저장하지 않고 바로 버립니다.
const model = tf.loadLayersModel('vendor/nsfw/model.json');
const cache = new Map();
async function score(url) {
  if (cache.has(url)) return cache.get(url);
  const bmp = await createImageBitmap(await (await fetch(url)).blob(), { resizeWidth: 224, resizeHeight: 224 });
  const canvas = new OffscreenCanvas(224, 224);
  canvas.getContext('2d').drawImage(bmp, 0, 0);
  const data = canvas.getContext('2d').getImageData(0, 0, 224, 224);
  const m = await model;
  const out = tf.tidy(() => m.predict(tf.browser.fromPixels(data).toFloat().div(255).expandDims(0)));
  const p = await out.data(); // Drawing, Hentai, Neutral, Porn, Sexy
  out.dispose(); bmp.close();
  const v = Math.min(1, p[1] + p[3] + p[4]);
  if (cache.size > 500) cache.clear();
  cache.set(url, v);
  return v;
}
chrome.runtime.onMessage.addListener((msg, sender, reply) => {
  if (msg.ffa !== 'offscreenScore') return;
  Promise.all(msg.urls.map((u) => score(u).catch(() => null)))
    .then((a) => { const ok = a.filter((v) => v !== null); reply(ok.length ? { ok: true, score: Math.max(...ok) } : { ok: false }); })
    .catch(() => reply({ ok: false }));
  return true;
});
