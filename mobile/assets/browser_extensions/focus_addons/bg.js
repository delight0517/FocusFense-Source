chrome.action.onClicked.addListener(() => chrome.runtime.openOptionsPage());
let making = null;
async function ensureOffscreen() {
  if (await chrome.offscreen.hasDocument()) return;
  making ||= chrome.offscreen.createDocument({ url: 'offscreen.html', reasons: ['BLOBS'], justification: '썸네일 점수를 기기 안에서 계산' }).finally(() => (making = null));
  await making;
}
chrome.runtime.onMessage.addListener((msg, sender, reply) => {
  if (msg.ffa === 'close' && sender.tab) chrome.tabs.remove(sender.tab.id);
  if (msg.ffa === 'score') {
    const urls = msg.urls.filter((u) => /^https:\/\/[^/]*(\.ytimg\.com|\.cdninstagram\.com|\.fbcdn\.net)\//.test(u));
    ensureOffscreen().then(() => chrome.runtime.sendMessage({ ffa: 'offscreenScore', urls })).then(reply, () => reply({ ok: false }));
    return true;
  }
});
