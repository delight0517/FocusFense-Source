(() => {
  const q = new URLSearchParams(location.search), way = q.get('way') || '';
  const $ = (id) => document.getElementById(id);
  $('way').textContent = way;
  // 주소는 저장해 둔 값에서만 읽습니다. 바깥에서 넣은 주소로는 보내지 않습니다.
  const go = async () => {
    const { ffaStopped = {} } = await chrome.storage.session.get('ffaStopped');
    const stop = ffaStopped[q.get('tab')];
    if (stop?.way === way) { await chrome.storage.session.set({ ffaPass: { tab: +q.get('tab'), url: stop.url } }); location.replace(stop.url); }
  };
  $('once').onclick = go;
  $('remove').onclick = async () => {
    const { ffaPath } = await chrome.storage.local.get('ffaPath');
    if (ffaPath) await chrome.storage.local.set({ ffaPath: { ...ffaPath, walls: (ffaPath.walls || []).filter((w) => w !== way) } });
    await go();
  };
  $('back').onclick = () => (history.length > 2 ? history.go(-2) : window.close());
})();
