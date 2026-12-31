const LANG_LABEL = { auto: '自动', 'zh-CN': '中文', en: '英文', ja: '日文', ko: '韩文', fr: '法文', de: '德文', es: '西班牙文', ru: '俄文' };

document.getElementById('toggle').onclick = async () => {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  if (tab?.id) chrome.tabs.sendMessage(tab.id, { type: 'togglePage' });
  window.close();
};
document.getElementById('options').onclick = () => chrome.runtime.openOptionsPage();

chrome.storage.sync.get(['engine', 'apiKey', 'deepLKey', 'target'], (s) => {
  const engineName = { googleFree: 'Google 免费机翻', openAI: 'AI 大模型', deepL: 'DeepL' }[s.engine || 'googleFree'];
  const hasKey = s.engine === 'openAI' ? !!s.apiKey : s.engine === 'deepL' ? !!s.deepLKey : true;
  document.getElementById('status').textContent =
    `当前引擎：${engineName} · 目标语言：${LANG_LABEL[s.target || 'auto'] || s.target}`
    + (hasKey ? '' : '（未填 Key，翻译会失败，请去设置里填）');
});

// 最近历史 + 统计（chrome.storage.local，与 background 共用 key）
chrome.storage.local.get({ wuglowHistory: [], wuglowStats: {} }, (s) => {
  const history = Array.isArray(s.wuglowHistory) ? s.wuglowHistory : [];
  const stats = s.wuglowStats || {};
  const favCount = history.filter(h => h.fav).length;
  document.getElementById('stats').textContent =
    `已翻译 ${stats.translateCount || 0} 次 · 朗读原文 ${stats.speakSourceCount || 0} 次 · `
    + `朗读译文 ${stats.speakResultCount || 0} 次 · 历史 ${history.length} 条 · 收藏 ${favCount} 条`;
  const ul = document.getElementById('history');
  if (!history.length) {
    ul.innerHTML = '<li class="empty">还没有划词记录，选中网页文字试试。</li>';
    return;
  }
  for (const h of history.slice(0, 5)) {
    const li = document.createElement('li');
    const trunc = (t) => (t && t.length > 40 ? t.slice(0, 40) + '…' : (t || ''));
    if (h.fav) {
      const star = document.createElement('span');
      star.className = 'fav';
      star.textContent = '★ ';
      li.appendChild(star);
    }
    const src = document.createElement('span');
    src.className = 'src';
    src.textContent = trunc(h.source) + ' → ';
    li.appendChild(src);
    li.appendChild(document.createTextNode(trunc(h.result)));
    ul.appendChild(li);
  }
});
