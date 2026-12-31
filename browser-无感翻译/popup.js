const LANG_LABEL = { auto: '自动', 'zh-CN': '中文', en: '英文', ja: '日文', ko: '韩文', fr: '法文', de: '德文', es: '西班牙文', ru: '俄文' };

document.getElementById('toggle').onclick = async () => {
  // 经后台按需注入（activeTab + scripting）；受限页面注入失败要明示，
  // 不能点完就关装作已翻译。
  const res = await chrome.runtime.sendMessage({ type: 'togglePageTab' }).catch(() => null);
  if (res?.ok) {
    window.close();
  } else {
    document.getElementById('status').textContent =
      '本页无法翻译（浏览器内部页/扩展商店等受限页面不支持），请换普通网页再试。';
  }
};

// 桌面连接状态：未连接必须明示记忆暂存本地，不假装已同步（架构文档 §5.2）
chrome.runtime.sendMessage({ type: 'getNativeStatus' }).then((res) => {
  const el = document.getElementById('nativeStatus');
  if (!res?.ok) { el.textContent = '桌面连接状态未知，记忆暂存本地。'; return; }
  const n = res.native;
  const pending = n.queueLength ? `待发送 ${n.queueLength} 条` : '';
  const dropped = n.dropped ? `，队列满已丢弃最旧 ${n.dropped} 条` : '';
  el.textContent = n.connected
    ? `已连接桌面 App，翻译/收藏写入桌面记忆${pending ? '（' + pending + '）' : ''}${dropped}。`
    : `未连接桌面 App，记忆暂存本地${pending ? '（' + pending + '，连上后自动补发）' : ''}${dropped}。`;
}).catch(() => {
  document.getElementById('nativeStatus').textContent = '桌面连接状态未知，记忆暂存本地。';
});

// 未授予全站权限时，划词不会自动弹出（权限收窄的取舍），明示替代入口
chrome.permissions.contains({ origins: ['https://*/*'] }, (granted) => {
  if (!granted) {
    document.getElementById('allSitesHint').textContent =
      '划词自动弹出未开启：选中后按 Alt+Q 或右键翻译；想自动弹出，去设置里开启「所有网站划词」。';
  }
});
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
