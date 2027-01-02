const T = window.__TAURI__;
const invoke = T ? T.core.invoke : async () => { throw new Error('请在 App 内运行'); };
const $ = id => document.getElementById(id);
const LANGS = [['auto','自动'],['zh','中文'],['en','英文'],['ja','日文'],['ko','韩文'],['fr','法文'],['de','德文'],['es','西班牙文'],['ru','俄文']];
const BCP = {zh:'zh-CN',en:'en-US',ja:'ja-JP',ko:'ko-KR',fr:'fr-FR',de:'de-DE',es:'es-ES',ru:'ru-RU'};
const store = {
  get(k,d){ try{ return JSON.parse(localStorage.getItem('wuglow-'+k)) ?? d }catch{ return d } },
  set(k,v){ localStorage.setItem('wuglow-'+k, JSON.stringify(v)) }
};
let settings = Object.assign({target:'auto',engine:'google',apiKey:'',apiBase:'',model:'',ttsModel:'',voice:'',voiceId:'',discoveredVoices:[],autoTranslate:true}, store.get('settings',{}));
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
    api_key:'',api_base:settings.apiBase,model:settings.model}});
  stats.translate++; store.set('stats',stats);
  return {source:text,result,srcLang,tgtLang,engine:settings.engine,fav:false,ts:Date.now()};
}
let audioEl = null;
function speakWeb(text,lang){
  const u = new SpeechSynthesisUtterance(text);
  u.lang = BCP[lang] || lang || 'en-US';
  const v = speechSynthesis.getVoices().find(v=>v.name===settings.voice);
  if(v) u.voice = v;
  speechSynthesis.cancel(); speechSynthesis.speak(u);
}
async function speak(text,lang,kind,hintEl){
  if(!text) return;
  stats[kind]++; store.set('stats',stats); renderStats();
  const hint = msg => { if(hintEl) hintEl.textContent = msg; };
  try{
    const r = await invoke('speech_synthesize',{text,language:BCP[lang]||lang||null,voiceId:settings.voiceId||null,rate:null,apiBase:settings.apiBase||null,model:settings.model||null,ttsModel:settings.ttsModel||null});
    if(r.audio_base64){
      if(audioEl) audioEl.pause();
      audioEl = new Audio('data:'+(r.mime||'audio/x-wav')+';base64,'+r.audio_base64);
      await audioEl.play();
      hint('朗读引擎：'+r.provider+(r.voice_name?' · '+r.voice_name:''));
    } else if(r.spoken_natively){
      hint('朗读引擎：'+r.provider+'（原生发声）');
    }
  }catch(e){
    // 所选音色合成失败（Edge 端点/DeepSeek·API Key/模型未识别/系统失败）：明示回退，不静默冒充
    hint('所选音色不可用，已回退系统语音：'+e);
    speakWeb(text,lang);
  }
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
  async function show(payload){
    const text = typeof payload==='string' ? payload : payload.text;
    $('popMeta').textContent = typeof payload==='string' ? '' :
      '来源：'+(payload.source==='ui_automation'?'UI Automation 取词':'剪贴板（已复制内容）')+(payload.app_context?' · '+payload.app_context:'');
    $('popSrc').textContent=text; $('popDst').textContent='翻译中…';
    try{ item=await doTranslate(text); $('popDst').textContent=item.result; saveHistory(item); }
    catch(e){ $('popDst').textContent='翻译失败：'+e; }
  }
  if(T) T.event.listen('popup-text',e=>show(e.payload));
  $('popClose').onclick=()=>T.window.getCurrentWindow().hide();
  $('popSpeakSrc').onclick=()=>item&&speak(item.source,item.srcLang,'speakSrc',$('popMeta'));
  $('popSpeakDst').onclick=()=>item&&speak(item.result,item.tgtLang,'speakDst',$('popMeta'));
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
  $('engine').value=settings.engine;
  // Key 不再回填/存 localStorage：只存 Windows 凭据管理器（secret_set），
  // 翻译时 Rust 内部注入。旧版明文 Key 一次性迁移后清除。
  $('apiKey').value='';
  $('apiBase').value=settings.apiBase; $('model').value=settings.model; $('ttsModel').value=settings.ttsModel||'';
  $('autoTranslate').checked=settings.autoTranslate;
  $('autoTranslate').onchange=e=>{settings.autoTranslate=e.target.checked;store.set('settings',settings);};
  (async()=>{
    if(settings.apiKey){
      try{ await invoke('secret_set',{key:'api_key',value:settings.apiKey});
        settings.apiKey=''; store.set('settings',settings);
        $('keyHint').textContent='旧版明文 Key 已迁移到 Windows 凭据管理器并清除本地副本。';
      }catch(e){ $('keyHint').textContent='Key 迁移到凭据管理器失败（仍保留旧副本）：'+e; }
    }
    try{
      if(await invoke('secret_exists',{key:'api_key'}))
        $('apiKey').placeholder='已存入 Windows 凭据管理器（留空不改，填新值覆盖）';
    }catch(e){ /* 非 Windows stub：保持默认提示 */ }
  })();
  /* 统一音色列表：Edge 美式/英式 + DeepSeek + 系统(OneCore) + API 自动识别，
     按 provider 分组；api:* 合成已接通（/audio/speech），失败时明示回退。 */
  const VOICE_GROUPS=[['edge','Edge（美式/英式）'],['deepseek','DeepSeek'],['api','API 自动识别'],['system','系统（OneCore）']];
  async function loadVoices(){
    let catalog=[];
    try{ catalog=await invoke('voice_catalog',{discovered:settings.discoveredVoices||[]}); }
    catch(e){ $('voiceHint').textContent='音色目录加载失败：'+e; }
    let html='<option value="">系统默认音色（按语言自动选）</option>';
    for(const [provider,label] of VOICE_GROUPS){
      const items=catalog.filter(v=>v.provider===provider);
      if(!items.length) continue;
      html+='<optgroup label="'+label+'">'+items.map(v=>
        '<option value="'+esc(v.id)+'"'+(v.id===settings.voiceId?' selected':'')+'>'+
        esc(v.name)+(v.language?' · '+esc(v.language):'')+(v.available?'':'（预留）')+'</option>').join('')+'</optgroup>';
    }
    $('voice').innerHTML=html;
    if(settings.voiceId) $('voice').value=settings.voiceId;
  }
  loadVoices();
  $('saveSettings').onclick=async()=>{
    const typedKey=$('apiKey').value.trim();
    Object.assign(settings,{engine:$('engine').value,apiBase:$('apiBase').value,model:$('model').value,ttsModel:$('ttsModel').value.trim(),voiceId:$('voice').value,apiKey:''});
    store.set('settings',settings);
    $('saveSettings').textContent='保存中…';
    try{
      if(typedKey){
        await invoke('secret_set',{key:'api_key',value:typedKey});
        $('apiKey').value='';
        $('apiKey').placeholder='已存入 Windows 凭据管理器（留空不改，填新值覆盖）';
      }
      // 新增/更换 API 后自动识别音色并加入列表（只存音色元数据，不存 Key）
      if(settings.engine==='ai' || settings.apiBase){
        const found=await invoke('discover_api_voices',{apiBase:settings.apiBase,apiKey:typedKey||null});
        if(found.tts_model && !settings.ttsModel){
          settings.ttsModel=found.tts_model; $('ttsModel').value=found.tts_model;
          store.set('settings',settings);
        }
        if(found.voices.length){
          const known=new Set((settings.discoveredVoices||[]).map(v=>v.id));
          settings.discoveredVoices=[...(settings.discoveredVoices||[]),
            ...found.voices.filter(v=>!known.has(v.id))];
          store.set('settings',settings);
          await loadVoices();
        }
        $('voiceHint').textContent=found.note;
      }
      $('saveSettings').textContent='已保存';
    }catch(e){
      $('saveSettings').textContent='保存失败';
      $('keyHint').textContent='保存失败：'+e;
    }
    setTimeout(()=>$('saveSettings').textContent='保存',1600);
  };
  $('testVoice').onclick=()=>{settings.voiceId=$('voice').value;speak('Hello, this is Wuglow. 你好，这是无感翻译。','en','speakDst',$('voiceHint'));};
  $('translate').onclick=runMain;
  let timer; $('src').oninput=()=>{ if(!settings.autoTranslate) return; clearTimeout(timer); timer=setTimeout(runMain,700); };
  $('speakSrc').onclick=()=>current&&speak(current.source,current.srcLang,'speakSrc',$('status'));
  $('speakDst').onclick=()=>current&&speak(current.result,current.tgtLang,'speakDst',$('status'));
  $('copyDst').onclick=()=>current&&navigator.clipboard.writeText(current.result);
  $('fav').onclick=()=>{ if(current){ current.fav=!current.fav; $('fav').textContent=current.fav?'★ 已收藏':'☆ 收藏'; saveHistory(current);} };
  $('search').oninput=renderHistory;
  $('clearHist').onclick=()=>{ if(confirm('清空全部历史？')){history=[];store.set('history',history);renderHistory();renderStats();} };
  $('demoPopup').onclick=async()=>{
    const sel = await invoke('get_selection',{allowClipboardFallback:true}).catch(()=>null);
    const payload = sel || {text:'Success',source:'clipboard',app_context:null};
    const w = T.window.getAllWindows ? (await T.window.getAllWindows()).find(w=>w.label==='popup') : null;
    if(w){ await w.show(); await w.setFocus(); await T.event.emitTo('popup','popup-text',payload); }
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
  $('captureOcr').onclick=async()=>{
    const win=T.window.getCurrentWindow();
    $('ocrText').textContent='截图识别中…';
    try{
      await win.hide();
      await new Promise(r=>setTimeout(r,350));
      const r=await invoke('capture_screen_ocr',{monitorIndex:null,language:null});
      const img=$('ocrPreview');
      img.src='data:image/png;base64,'+r.png_base64; img.style.display='block';
      $('ocrText').textContent=r.text+(r.language?'\n（OCR 语言：'+r.language+'）':'');
      current=await doTranslate(r.text); $('ocrDst').textContent=current.result;
      saveHistory(current); renderStats();
    }catch(e){ $('ocrText').textContent='截图 OCR 失败：'+e; }
    finally{ await win.show(); await win.setFocus(); }
  };
  $('drop').onclick=()=>$('drop').focus();
  document.addEventListener('paste',e=>{
    const f=[...(e.clipboardData?.files||[])].find(f=>f.type.startsWith('image/'));
    if(f) ocrFile(f);
  });
  $('drop').ondragover=e=>e.preventDefault();
  $('drop').ondrop=e=>{e.preventDefault(); const f=e.dataTransfer.files[0]; if(f) ocrFile(f);};
  $('ocrSpeak').onclick=()=>current&&speak(current.result,current.tgtLang,'speakDst',$('ocrText'));
  $('ocrCopy').onclick=()=>current&&navigator.clipboard.writeText(current.result);
  if(T) T.event.listen('goto',e=>document.querySelector(`[data-page="${e.payload}"]`)?.click());
  renderHistory(); renderStats();
}
