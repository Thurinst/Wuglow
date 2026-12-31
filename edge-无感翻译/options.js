const DEFAULTS = {
  engine: 'googleFree',
  apiBaseURL: 'https://api.openai.com/v1',
  apiKey: '', model: 'gpt-4o-mini', deepLKey: '',
  target: 'auto', bilingual: true, autoTranslate: false,
};
const $ = (id) => document.getElementById(id);

function refreshVisibility() {
  $('aiFields').style.display = $('engine').value === 'openAI' ? 'block' : 'none';
  $('deeplFields').style.display = $('engine').value === 'deepL' ? 'block' : 'none';
}
$('engine').addEventListener('change', refreshVisibility);

chrome.storage.sync.get(DEFAULTS, (s) => {
  $('engine').value = s.engine;
  $('apiBaseURL').value = s.apiBaseURL;
  $('apiKey').value = s.apiKey;
  $('model').value = s.model;
  $('deepLKey').value = s.deepLKey;
  $('target').value = s.target;
  $('bilingual').checked = s.bilingual;
  $('autoTranslate').checked = s.autoTranslate;
  refreshVisibility();
});

$('save').onclick = () => {
  chrome.storage.sync.set({
    engine: $('engine').value,
    apiBaseURL: $('apiBaseURL').value.trim(),
    apiKey: $('apiKey').value.trim(),
    model: $('model').value.trim() || 'gpt-4o-mini',
    deepLKey: $('deepLKey').value.trim(),
    target: $('target').value,
    bilingual: $('bilingual').checked,
    autoTranslate: $('autoTranslate').checked,
  }, () => {
    const el = $('saved');
    el.style.display = 'inline';
    setTimeout(() => el.style.display = 'none', 2000);
  });
};

// ---------- 划词历史：导出 / 清空（chrome.storage.local） ----------
function refreshHistoryInfo() {
  chrome.storage.local.get({ wuglowHistory: [], wuglowStats: {} }, (s) => {
    const history = Array.isArray(s.wuglowHistory) ? s.wuglowHistory : [];
    const stats = s.wuglowStats || {};
    const favCount = history.filter(h => h.fav).length;
    $('historyInfo').textContent =
      `历史 ${history.length} 条（收藏 ${favCount} 条）· 已翻译 ${stats.translateCount || 0} 次 · `
      + `朗读原文 ${stats.speakSourceCount || 0} 次 · 朗读译文 ${stats.speakResultCount || 0} 次`;
  });
}
refreshHistoryInfo();

$('exportHistory').onclick = () => {
  chrome.storage.local.get({ wuglowHistory: [], wuglowStats: {} }, (s) => {
    const payload = {
      app: 'Wuglow', kind: 'extension-history', version: '1.1.0',
      exportedAt: new Date().toISOString(),
      stats: s.wuglowStats || {}, history: s.wuglowHistory || [],
    };
    const blob = new Blob([JSON.stringify(payload, null, 2)], { type: 'application/json' });
    const a = document.createElement('a');
    a.href = URL.createObjectURL(blob);
    a.download = 'wuglow-history.json';
    a.click();
    URL.revokeObjectURL(a.href);
    $('historyMsg').textContent = '已导出 ✓';
  });
};

$('clearHistory').onclick = () => {
  if (!confirm('确定清空全部划词历史（含收藏）吗？统计计数保留。')) return;
  chrome.storage.local.set({ wuglowHistory: [] }, () => {
    $('historyMsg').textContent = '已清空 ✓';
    refreshHistoryInfo();
  });
};
