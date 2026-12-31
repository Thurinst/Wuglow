// 后台 Service Worker：统一走这里调翻译接口，避免页面 CSP 拦截。
// content.js 只发消息，不直接 fetch 翻译接口。
// v1.1.0：多语言目标（自动识别源语言 + 同语言翻转）、划词历史/收藏/统计
// （chrome.storage.local，key: wuglowHistory / wuglowStats）。

const DEFAULTS = {
  engine: 'googleFree', // googleFree | openAI | deepL
  apiBaseURL: 'https://api.openai.com/v1',
  apiKey: '',
  model: 'gpt-4o-mini',
  deepLKey: '',
  target: 'auto', // auto | zh-CN | en | ja | ko | fr | de | es | ru
  bilingual: true, // true=原文+译文对照，false=只显示译文替换原文
  autoTranslate: false, // 打开网页自动翻译（默认关，手动 Alt+T 开）
};

// 目标语言表：三引擎映射。google=tl 代码，deepl=target_lang，ai=提示词语言名，bcp47=朗读。
const LANGS = {
  'zh-CN': { label: '中文', google: 'zh-CN', deepl: 'ZH', ai: 'Simplified Chinese', bcp47: 'zh-CN' },
  en: { label: '英文', google: 'en', deepl: 'EN-US', ai: 'English', bcp47: 'en-US' },
  ja: { label: '日文', google: 'ja', deepl: 'JA', ai: 'Japanese', bcp47: 'ja-JP' },
  ko: { label: '韩文', google: 'ko', deepl: 'KO', ai: 'Korean', bcp47: 'ko-KR' },
  fr: { label: '法文', google: 'fr', deepl: 'FR', ai: 'French', bcp47: 'fr-FR' },
  de: { label: '德文', google: 'de', deepl: 'DE', ai: 'German', bcp47: 'de-DE' },
  es: { label: '西班牙文', google: 'es', deepl: 'ES', ai: 'Spanish', bcp47: 'es-ES' },
  ru: { label: '俄文', google: 'ru', deepl: 'RU', ai: 'Russian', bcp47: 'ru-RU' },
};

// 自动识别源语言：先看文字系统（假名/谚文/西里尔/汉字），拉丁字母再用
// 变音符号 + 常见虚词粗分法/德/西，其余按英文。识别只是决定翻转与朗读，
// 引擎侧仍传 sl=auto / 不传 source_lang，由引擎自己判源语言。
function detectLang(text) {
  const t = String(text || '');
  if (/[\u3040-\u30ff]/.test(t)) return 'ja'; // 平假名/片假名
  if (/[\uac00-\ud7a3]/.test(t)) return 'ko'; // 谚文
  if (/[\u0400-\u04ff]/.test(t)) return 'ru'; // 西里尔
  if (/[\u4e00-\u9fff]/.test(t)) return 'zh-CN'; // 汉字（无假名时按中文）
  const low = ' ' + t.toLowerCase() + ' ';
  const score = (words) => words.reduce((n, w) => n + (low.includes(' ' + w + ' ') ? 1 : 0), 0);
  const fr = score(['le', 'la', 'les', 'des', 'est', 'je', 'vous', 'merci', 'bonjour']) + (/[àâçéèêëîïôùûüÿœæ]/.test(low) ? 1 : 0);
  const de = score(['der', 'die', 'das', 'und', 'ist', 'ich', 'nicht', 'danke', 'guten']) + (/[äöüß]/.test(low) ? 1 : 0);
  const es = score(['el', 'los', 'las', 'una', 'gracias', 'hola', 'por', 'para']) + (/[áéíóúñ¡¿]/.test(low) ? 1 : 0);
  const best = Math.max(fr, de, es);
  if (best >= 2) return fr === best ? 'fr' : de === best ? 'de' : 'es';
  return 'en';
}

// 决定实际目标语言：
// - target=auto：中文→英文，其余→中文（旧行为）。
// - target 为具体语言且与源语言相同：翻转（中文→英文，其余→中文），不翻出原文。
function resolveTarget(text, target) {
  const src = detectLang(text);
  if (!target || target === 'auto' || !LANGS[target]) {
    return { src, tgt: src === 'zh-CN' ? 'en' : 'zh-CN' };
  }
  if (target === src) return { src, tgt: src === 'zh-CN' ? 'en' : 'zh-CN' };
  return { src, tgt: target };
}

async function googleTranslate(text, target) {
  const tl = (LANGS[target] || LANGS['zh-CN']).google;
  const url = 'https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl='
    + encodeURIComponent(tl) + '&dt=t&q=' + encodeURIComponent(text);
  const res = await fetch(url, { headers: { 'User-Agent': 'Mozilla/5.0' } });
  if (!res.ok) throw new Error('Google 翻译返回 ' + res.status);
  const json = await res.json();
  const out = (json[0] || []).map(s => s[0]).filter(Boolean).join('');
  if (!out) throw new Error('Google 翻译返回为空');
  return out;
}

async function openAITranslate(text, target, cfg) {
  if (!cfg.apiKey) throw new Error('请先在设置里填写 AI API Key');
  const targetName = (LANGS[target] || LANGS['zh-CN']).ai;
  const base = cfg.apiBaseURL.replace(/\/+$/, '');
  const res = await fetch(base + '/chat/completions', {
    method: 'POST',
    headers: {
      'Authorization': 'Bearer ' + cfg.apiKey,
      'Content-Type': 'application/json',
    },
    body: JSON.stringify({
      model: cfg.model || 'gpt-4o-mini',
      temperature: 0.2,
      messages: [
        { role: 'system', content: `You are a professional translator. Translate the user text into ${targetName}. Return ONLY the translation, no explanation, no quotes. Preserve line breaks.` },
        { role: 'user', content: text },
      ],
    }),
  });
  if (!res.ok) throw new Error('AI 接口返回 ' + res.status + '：' + (await res.text()).slice(0, 200));
  const json = await res.json();
  const out = (json.choices?.[0]?.message?.content || '').trim();
  if (!out) throw new Error('AI 接口返回为空');
  return out;
}

async function deepLTranslate(text, target, cfg) {
  if (!cfg.deepLKey) throw new Error('请先在设置里填写 DeepL Key');
  const tl = (LANGS[target] || LANGS['zh-CN']).deepl;
  const host = cfg.deepLKey.endsWith(':fx') ? 'https://api-free.deepl.com' : 'https://api.deepl.com';
  const res = await fetch(host + '/v2/translate', {
    method: 'POST',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    body: new URLSearchParams({ auth_key: cfg.deepLKey, text, target_lang: tl }),
  });
  if (!res.ok) throw new Error('DeepL 返回 ' + res.status);
  const json = await res.json();
  const out = json.translations?.[0]?.text;
  if (!out) throw new Error('DeepL 返回为空');
  return out;
}

function engineFn(cfg, target) {
  return cfg.engine === 'openAI' ? (txt) => openAITranslate(txt, target, cfg)
    : cfg.engine === 'deepL' ? (txt) => deepLTranslate(txt, target, cfg)
    : (txt) => googleTranslate(txt, target);
}

// ---------- 历史 / 收藏 / 统计（chrome.storage.local） ----------
const HISTORY_MAX = 200;
const EMPTY_STATS = { translateCount: 0, speakSourceCount: 0, speakResultCount: 0 };

async function getLocal() {
  const s = await chrome.storage.local.get({ wuglowHistory: [], wuglowStats: EMPTY_STATS });
  return {
    history: Array.isArray(s.wuglowHistory) ? s.wuglowHistory : [],
    stats: { ...EMPTY_STATS, ...(s.wuglowStats || {}) },
  };
}

async function recordHistory(entry, statsDelta) {
  const { history, stats } = await getLocal();
  if (entry) {
    history.unshift(entry);
    history.length = Math.min(history.length, HISTORY_MAX);
  }
  for (const [k, v] of Object.entries(statsDelta || {})) stats[k] = (stats[k] || 0) + v;
  await chrome.storage.local.set({ wuglowHistory: history, wuglowStats: stats });
  return { history, stats };
}

// 批量翻译：全文翻译时多段合并成一次请求，省次数、保上下文。
// 用 \n§N§ 分隔，译完再按标记拆回来；拆不开就逐段重试。
async function translateBatch(texts, cfg) {
  const targets = texts.map(t => resolveTarget(t, cfg.target).tgt);
  // 目标语言不一致时（多语言混排页）按语言分组翻译
  const groups = {};
  texts.forEach((t, i) => { (groups[targets[i]] ||= []).push([i, t]); });
  const out = new Array(texts.length);
  for (const [tl, items] of Object.entries(groups)) {
    if (cfg.engine === 'openAI') {
      // AI 按段逐条翻，质量比合并高，且不易丢段
      for (const [i, t] of items) out[i] = await openAITranslate(t, tl, cfg);
    } else {
      const fn = engineFn(cfg, tl);
      const joined = items.map(([, t], k) => `\n§${k}§\n${t}`).join('\n');
      const translated = await fn(joined);
      const map = {};
      translated.replace(/§(\d+)§\s*([\s\S]*?)(?=§\d+§|$)/g, (_, k, v) => { map[k] = v.trim(); return ''; });
      if (Object.keys(map).length === items.length) {
        items.forEach(([,], k) => { out[items[k][0]] = map[k] || ''; });
      } else {
        // 拆分失败：逐段重试
        for (const [i, t] of items) out[i] = await fn(t);
      }
    }
  }
  return out;
}

chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  (async () => {
    const cfg = { ...DEFAULTS, ...(await chrome.storage.sync.get(DEFAULTS)) };
    if (msg.type === 'translate') {
      const { src, tgt } = resolveTarget(msg.text, cfg.target);
      const text = await engineFn(cfg, tgt)(msg.text);
      const entry = {
        id: Date.now().toString(36) + Math.random().toString(36).slice(2, 8),
        source: msg.text, result: text, srcLang: src, tgtLang: tgt,
        engine: cfg.engine, fav: false, ts: Date.now(),
      };
      await recordHistory(entry, { translateCount: 1 });
      sendResponse({ ok: true, text, srcLang: src, tgtLang: tgt, historyId: entry.id });
    } else if (msg.type === 'translateBatch') {
      const texts = await translateBatch(msg.texts, cfg);
      // 全文翻译只计统计、不进划词历史（段落太多会冲掉划词记录）
      await recordHistory(null, { translateCount: texts.filter(Boolean).length });
      sendResponse({ ok: true, texts });
    } else if (msg.type === 'toggleFavorite') {
      const { history } = await getLocal();
      const item = history.find(h => h.id === msg.historyId)
        || history.find(h => h.source === msg.source && h.result === msg.result);
      if (!item) { sendResponse({ ok: false, error: '历史里找不到这条' }); return; }
      item.fav = !item.fav;
      await chrome.storage.local.set({ wuglowHistory: history });
      sendResponse({ ok: true, fav: item.fav });
    } else if (msg.type === 'recordSpeak') {
      const key = msg.kind === 'source' ? 'speakSourceCount' : 'speakResultCount';
      const { stats } = await recordHistory(null, { [key]: 1 });
      sendResponse({ ok: true, stats });
    } else if (msg.type === 'getLocal') {
      sendResponse({ ok: true, ...(await getLocal()) });
    } else if (msg.type === 'getSettings') {
      sendResponse({ ok: true, settings: cfg });
    }
  })().catch(e => sendResponse({ ok: false, error: String(e.message || e) }));
  return true; // 异步回包
});

chrome.commands.onCommand.addListener(async (command) => {
  const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
  if (!tab?.id) return;
  if (command === 'toggle-translate') chrome.tabs.sendMessage(tab.id, { type: 'togglePage' });
  if (command === 'translate-selection') chrome.tabs.sendMessage(tab.id, { type: 'translateSelection' });
});

chrome.contextMenus.onClicked.addListener((info, tab) => {
  if (info.menuItemId === 'translate-selection' && tab?.id) {
    chrome.tabs.sendMessage(tab.id, { type: 'translateSelection' });
  }
});

chrome.runtime.onInstalled.addListener(() => {
  chrome.contextMenus.create({
    id: 'translate-selection', title: '翻译选中文字', contexts: ['selection'],
  });
});
