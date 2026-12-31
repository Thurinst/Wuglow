const T = window.__TAURI__;
const invoke = T ? T.core.invoke : async () => { throw new Error('请在 App 内运行'); };
const $ = id => document.getElementById(id);
const LANGS = [['auto','自动'],['zh','中文'],['en','英文'],['ja','日文'],['ko','韩文'],['fr','法文'],['de','德文'],['es','西班牙文'],['ru','俄文']];
const BCP = {zh:'zh-CN',en:'en-US',ja:'ja-JP',ko:'ko-KR',fr:'fr-FR',de:'de-DE',es:'es-ES',ru:'ru-RU'};
const store = {
  get(k,d){ try{ return JSON.parse(localStorage.getItem('wuglow-'+k)) ?? d }catch{ return d } },
  set(k,v){ localStorage.setItem('wuglow-'+k, JSON.stringify(v)) }
};
let settings = Object.assign({target:'auto',engine:'google',apiKey:'',apiBase:'',model:'',voice:'',autoTranslate:true}, store.get('settings',{}));
let history = store.get('history',[]);
let stats = Object.assign({translate:0,speakSrc:0,speakDst:0}, store.get('stats',{}));
let current = null;

function detect(s){
  if(/[\u3040-\u30ff]/.test(s)) return 'ja';
  if(/[\uac00-\ud7af]/.test(s)) return 'ko';
  if(/[\u0400-\u04ff]/.test(s)) return 'ru';
  if(/[\u4e00-\u9fff]/.test(s)) return 'zh';
  if(/[àâçéèêëîïôûùüÿœæ]/i.test(s)) return 'fr';
  if(/[äöüß]/i.test(s)) return 'de';
  if(/[áéíóúñ¡¿]/i.test(s)) return 'es';
  return 'en';
}
function resolveTarget(src){
  const s = detect(src); let t = settings.target;
  if(t==='auto' || t===s) t = s==='zh' ? 'en' : 'zh';
  return {srcLang:s, tgtLang:t};
}
async function doTranslate(text){
  const {srcLang,tgtLang} = resolveTarget(text);
  const result = await invoke('translate',{req:{text,target:tgtLang,engine:settings.engine,
    api_key:settings.apiKey,api_base:settings.apiBase,model:settings.model}});
  stats.translate++; store.set('stats',stats);
  return {source:text,result,srcLang,tgtLang,engine:settings.engine,fav:false,ts:Date.now()};
}
function speak(text,lang,kind){
  if(!text) return;
  const u = new SpeechSynthesisUtterance(text);
  u.lang = BCP[lang] || 'en-US';
  const v = speechSynthesis.getVoices().find(v=>v.name===settings.voice);
  if(v) u.voice = v;
  speechSynthesis.cancel(); speechSynthesis.speak(u);
  stats[kind]++; store.set('stats',stats); renderStats();
}
function saveHistory(item){
  const i = history.findIndex(h=>h.source===item.source && h.tgtLang===item.tgtLang);
  if(i>=0){ item.fav = history[i].fav; history.splice(i,1); }
  history.unshift(item); history = history.slice(0,500); store.set('history',history); renderHistory();
}
function renderHistory(){
  const q = ($('search').value||'').toLowerCase();
  $('history').innerHTML = history.filter(h=>!q||h.source.toLowerCase().includes(q)||h.result.toLowerCase().includes(q))
    .map((h,i)=>`<div class="hitem" data-i="${history.indexOf(h)}"><b>${h.fav?'★ ':''}${esc(h.source)}</b><span>${esc(h.result)} · ${h.srcLang} → ${h.tgtLang}</span></div>`).join('');
  $('histCount').textContent = `共 ${history.length} 条`;
  document.querySelectorAll('.hitem').forEach(el=>el.onclick=()=>{
    const h = history[+el.dataset.i]; current=h; $('src').value=h.source; $('dst').textContent=h.result; $('fav').textContent=h.fav?'★ 已收藏':'☆ 收藏';
  });
}
const esc = s => s.replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
function renderStats(){
  $('statsCard').innerHTML = [['翻译次数',stats.translate],['原文朗读点击',stats.speakSrc],
    ['译文朗读点击',stats.speakDst],['历史条数',history.length],['收藏条数',history.filter(h=>h.fav).length]]
    .map(([k,v])=>`<div class="stat"><span>${k}</span><b>${v}</b></div>`).join('');
}
async function runMain(){
  const text = $('src').value.trim(); if(!text) return;
  $('status').textContent='翻译中…';
  try{
    current = await doTranslate(text);
    $('dst').textContent = current.result;
    $('dirHint').textContent = `识别为${current.srcLang} → 译为${current.tgtLang}`;
    $('fav').textContent='☆ 收藏'; $('status').textContent='';
    saveHistory(current); renderStats();
  }catch(e){ $('status').textContent = '翻译失败：'+e; }
}

/* popup window */
if(new URLSearchParams(location.search).has('popup')){
  $('app').hidden = true; $('popup').hidden = false;
  let item=null;
  async function show(text){
    $('popSrc').textContent=text; $('popDst').textContent='翻译中…';
    try{ item=await doTranslate(text); $('popDst').textContent=item.result; saveHistory(item); }
    catch(e){ $('popDst').textContent='翻译失败：'+e; }
  }
  if(T) T.event.listen('popup-text',e=>show(e.payload));
  $('popClose').onclick=()=>T.window.getCurrentWindow().hide();
  $('popSpeakSrc').onclick=()=>item&&speak(item.source,item.srcLang,'speakSrc');
  $('popSpeakDst').onclick=()=>item&&speak(item.result,item.tgtLang,'speakDst');
  $('popCopy').onclick=()=>item&&navigator.clipboard.writeText(item.result);
  $('popFav').onclick=()=>{ if(item){ item.fav=!item.fav; $('popFav').textContent=item.fav?'★':'☆'; saveHistory(item);} };
} else {
  document.querySelectorAll('.nav').forEach(b=>b.onclick=()=>{
    document.querySelectorAll('.nav').forEach(x=>x.classList.toggle('active',x===b));
    document.querySelectorAll('.page').forEach(p=>p.classList.toggle('active',p.id==='page-'+b.dataset.page));
    if(b.dataset.page==='stats') renderStats();
  });
  for(const sel of [$('target'),$('target2')]){
    sel.innerHTML = LANGS.map(([v,n])=>`<option value="${v}">${n}</option>`).join('');
    sel.value = settings.target;
    sel.onchange=()=>{ settings.target=sel.value; $('target').value=sel.value; $('target2').value=sel.value; store.set('settings',settings); };
  }
  $('engine').value=settings.engine; $('apiKey').value=settings.apiKey;
  $('apiBase').value=settings.apiBase; $('model').value=settings.model;
  $('autoTranslate').checked=settings.autoTranslate;
  $('autoTranslate').onchange=e=>{settings.autoTranslate=e.target.checked;store.set('settings',settings);};
  function voices(){
    const vs=speechSynthesis.getVoices();
    $('voice').innerHTML='<option value="">系统默认音色</option>'+vs.map(v=>`<option ${v.name===settings.voice?'selected':''}>${esc(v.name)}</option>`).join('');
  }
  voices(); speechSynthesis.onvoiceschanged=voices;
  $('saveSettings').onclick=()=>{
    Object.assign(settings,{engine:$('engine').value,apiKey:$('apiKey').value,apiBase:$('apiBase').value,model:$('model').value,voice:$('voice').value});
    store.set('settings',settings); $('saveSettings').textContent='已保存'; setTimeout(()=>$('saveSettings').textContent='保存',1200);
  };
  $('testVoice').onclick=()=>{settings.voice=$('voice').value;speak('Hello, this is Wuglow. 你好，这是无感翻译。','en','speakDst');};
  $('translate').onclick=runMain;
  let timer; $('src').oninput=()=>{ if(!settings.autoTranslate) return; clearTimeout(timer); timer=setTimeout(runMain,700); };
  $('speakSrc').onclick=()=>current&&speak(current.source,current.srcLang,'speakSrc');
  $('speakDst').onclick=()=>current&&speak(current.result,current.tgtLang,'speakDst');
  $('copyDst').onclick=()=>current&&navigator.clipboard.writeText(current.result);
  $('fav').onclick=()=>{ if(current){ current.fav=!current.fav; $('fav').textContent=current.fav?'★ 已收藏':'☆ 收藏'; saveHistory(current);} };
  $('search').oninput=renderHistory;
  $('clearHist').onclick=()=>{ if(confirm('清空全部历史？')){history=[];store.set('history',history);renderHistory();renderStats();} };
  $('demoPopup').onclick=async()=>{
    const text = await invoke('read_clipboard').catch(()=> 'Success');
    const w = T.window.getAllWindows ? (await T.window.getAllWindows()).find(w=>w.label==='popup') : null;
    if(w){ await w.show(); await w.setFocus(); await T.event.emitTo('popup','popup-text',text||'Success'); }
  };
  async function ocrFile(file){
    const buf = await file.arrayBuffer();
    let bin=''; new Uint8Array(buf).forEach(b=>bin+=String.fromCharCode(b));
    $('ocrText').textContent='OCR 识别中…';
    try{
      const text = await invoke('ocr_image',{base64Png:btoa(bin)});
      $('ocrText').textContent=text;
      current = await doTranslate(text); $('ocrDst').textContent=current.result; saveHistory(current); renderStats();
    }catch(e){ $('ocrText').textContent='OCR 失败：'+e; }
  }
  $('drop').onclick=()=>$('drop').focus();
  document.addEventListener('paste',e=>{
    const f=[...(e.clipboardData?.files||[])].find(f=>f.type.startsWith('image/'));
    if(f) ocrFile(f);
  });
  $('drop').ondragover=e=>e.preventDefault();
  $('drop').ondrop=e=>{e.preventDefault(); const f=e.dataTransfer.files[0]; if(f) ocrFile(f);};
  $('ocrSpeak').onclick=()=>current&&speak(current.result,current.tgtLang,'speakDst');
  $('ocrCopy').onclick=()=>current&&navigator.clipboard.writeText(current.result);
  if(T) T.event.listen('goto',e=>document.querySelector(`[data-page="${e.payload}"]`)?.click());
  renderHistory(); renderStats();
}
