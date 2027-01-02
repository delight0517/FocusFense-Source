chrome.action.onClicked.addListener(() => chrome.runtime.openOptionsPage());
let making = null;
async function ensureOffscreen() {
  if (await chrome.offscreen.hasDocument()) return;
  making ||= chrome.offscreen.createDocument({ url: 'offscreen.html', reasons: ['BLOBS'], justification: '썸네일 점수를 기기 안에서 계산' }).finally(() => (making = null));
  await making;
}
chrome.runtime.onMessage.addListener((msg, sender, reply) => {
  if (msg.ffa === 'close' && sender.tab) chrome.tabs.remove(sender.tab.id);
  if (msg.ffa === 'go' && sender.tab && /^https?:\/\//.test(msg.url)) chrome.tabs.update(sender.tab.id, { url: msg.url });
  if (msg.ffa === 'score') {
    const urls = msg.urls.filter((u) => /^https:\/\/[^/]*(\.ytimg\.com|\.cdninstagram\.com|\.fbcdn\.net)\//.test(u));
    ensureOffscreen().then(() => chrome.runtime.sendMessage({ ffa: 'offscreenScore', urls })).then(reply, () => reply({ ok: false }));
    return true;
  }
});

// 덜어 낸 길: 켠 벽이 있을 때만, 그 길로 들어서면 확인 창을 먼저 보여 줍니다.
importScripts('path_core.js');
async function onNav({ tabId, frameId, url }) {
  if (frameId !== 0) return;
  const to = PATHS.host(url);
  if (!to) return;
  const s = await chrome.storage.session.get(['ffaAt', 'ffaPass', 'ffaStopped']);
  const at = s.ffaAt || {}, from = at[tabId] || PATHS.S, way = PATHS.key(from, to);
  const { ffaPath } = await chrome.storage.local.get('ffaPath');
  const passed = s.ffaPass?.tab === tabId && s.ffaPass.url === url;
  if (passed) await chrome.storage.session.remove('ffaPass');
  if (from !== to && !passed && ffaPath?.walls?.includes(way)) {
    await chrome.storage.session.set({ ffaStopped: { ...s.ffaStopped, [tabId]: { url, way } } });
    await chrome.tabs.update(tabId, { url: chrome.runtime.getURL(`wall.html?tab=${tabId}&way=${encodeURIComponent(way)}`) });
    return;
  }
  await chrome.storage.session.set({ ffaAt: { ...at, [tabId]: to } });
  if (from !== to) await tell(tabId, to, ffaPath);
}
// 다음 한 걸음 알려 주기: 아이콘 글자와 설명으로만. 확신이 없으면 비웁니다.
async function tell(tabId, to, ffaPath) {
  const { ffaTrail = {} } = await chrome.storage.session.get('ffaTrail');
  const last = ffaTrail[tabId];
  const path = last && Date.now() - last.t < 30 * 60000 ? [...last.path, to].slice(-2) : [PATHS.S, to];
  await chrome.storage.session.set({ ffaTrail: { ...ffaTrail, [tabId]: { path, t: Date.now() } } });
  const a = ffaPath?.tell ? PATHS.advise(ffaPath.next, path, Date.now()) : null;
  await chrome.action.setBadgeText({ tabId, text: a ? (a.instead ? '!' : '→') : '' });
  await chrome.action.setTitle({ tabId, title: a ? `다음은 ${a.next} 같아요` + (a.instead ? ` · 대신 ${a.instead}` : '') : '설정 열기' });
}
let watching = false;
function watchNav() {
  if (watching || !chrome.webNavigation) return;
  watching = true;
  chrome.webNavigation.onBeforeNavigate.addListener(onNav);
  // 새 탭으로 연 링크도 어디서 왔는지 이어 줍니다.
  chrome.webNavigation.onCreatedNavigationTarget.addListener(async ({ sourceTabId, tabId }) => {
    const { ffaAt = {} } = await chrome.storage.session.get('ffaAt');
    if (ffaAt[sourceTabId]) await chrome.storage.session.set({ ffaAt: { ...ffaAt, [tabId]: ffaAt[sourceTabId] } });
  });
}
watchNav();
chrome.permissions?.onAdded.addListener(watchNav);
