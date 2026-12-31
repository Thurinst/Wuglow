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

// 全站划词开关的真实状态以浏览器权限为准，不存一份可能对不上的设置
chrome.permissions.contains({ origins: ['https://*/*'] }, (granted) => {
  $('allSites').checked = !!granted;
});

// 桌面连接状态明示（未连接 = 记忆暂存本地，连上自动补发）
chrome.runtime.sendMessage({ type: 'getNativeStatus' }).then((res) => {
  const el = $('nativeStatus');
  if (!res?.ok) { el.textContent = '桌面连接状态未知，翻译/收藏记忆暂存本地。'; return; }
  const n = res.native;
  const pending = n.queueLength ? `待发送 ${n.queueLength} 条` : '';
  el.textContent = n.connected
    ? `已连接桌面 App${n.coreVersion ? '（核心 ' + n.coreVersion + '）' : ''}，翻译/收藏写入桌面记忆${pending ? '（' + pending + '）' : ''}。`
    : `未连接桌面 App，记忆暂存本地${pending ? '（' + pending + '，连上后自动补发）' : ''}。桌面 App 未运行或未安装时即如此，本地历史/统计照常。`;
}).catch(() => {
  $('nativeStatus').textContent = '桌面连接状态未知，翻译/收藏记忆暂存本地。';
});

$('save').onclick = async () => {
  const engine = $('engine').value;
  const apiBaseURL = $('apiBaseURL').value.trim();
  const wantAllSites = $('allSites').checked || $('autoTranslate').checked;
  // 权限收窄后需要按需申请的来源：
  // 1) 全站划词/自动翻译 -> https://*/*（optional_host_permissions）
  // 2) AI 自定义接口域名（Google/DeepL 已在 manifest 固定授权）
  const origins = [];
  if (wantAllSites) origins.push('https://*/*');
  if (engine === 'openAI' && apiBaseURL) {
    try {
      const origin = new URL(apiBaseURL).origin;
      if (origin.startsWith('https://')) origins.push(origin + '/*');
    } catch (_) { /* 地址不合法时翻译会报错，这里不拦保存 */ }
  }
  if (!wantAllSites) {
    // 关闭全站划词：先撤销全站权限（后台随即注销常驻 content script），
    // 再申请 AI 接口域名，避免撤销通配时连带影响刚申请的具体域名。
    await chrome.permissions.remove({ origins: ['https://*/*'] }).catch(() => false);
  }
  let granted = true;
  if (origins.length) {
    granted = await chrome.permissions.request({ origins }).catch(() => false);
  }
  if (granted && wantAllSites) $('allSites').checked = true;
  if (!granted) {
    // 没拿到授权就不假装开启：全站/自动翻译回落关闭并明示
    $('allSites').checked = false;
    $('autoTranslate').checked = false;
    alert('未授予网站访问权限：全站划词/自动翻译未开启（Alt+T、Alt+Q、右键翻译照常）；'
      + '若选了 AI 引擎且接口域名未授权，AI 翻译会失败。');
  }
  await chrome.storage.sync.set({
    engine,
    apiBaseURL,
    apiKey: $('apiKey').value.trim(),
    model: $('model').value.trim() || 'gpt-4o-mini',
    deepLKey: $('deepLKey').value.trim(),
    target: $('target').value,
    bilingual: $('bilingual').checked,
    autoTranslate: $('autoTranslate').checked,
  });
  // 让后台按最新权限对齐动态注册（permissions 事件也会触发，这里双保险）
  chrome.runtime.sendMessage({ type: 'syncContentScript' }).catch(() => {});
  const el = $('saved');
  el.style.display = 'inline';
  setTimeout(() => el.style.display = 'none', 2000);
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
      app: 'Wuglow', kind: 'extension-history', version: '1.2.0',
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
