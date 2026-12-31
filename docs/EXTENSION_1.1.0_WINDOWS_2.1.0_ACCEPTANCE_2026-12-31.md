# 浏览器扩展 1.1.0 + Windows 2.1.0 对齐 Mac 可行功能 — 验收文档（2026-12-31）

范围：把 Mac 版已有的多语言目标 / 历史收藏 / 朗读 / 统计，对齐到浏览器扩展
（`browser-无感翻译/` 与 `edge-无感翻译/` 同代码）与 Windows 版
（`windows-无感翻译/wuganfanyi.py`）。不发布 Release。

## 扩展 1.1.0（manifest version 1.0.0 → 1.1.0）

- 多语言目标：设置页目标语言扩展为 自动 / 中 / 英 / 日 / 韩 / 法 / 德 / 西 / 俄。
  源语言自动识别（假名→日、谚文→韩、西里尔→俄、汉字→中、拉丁字母用变音符号+
  虚词粗分法/德/西、其余英）；三引擎映射：Google `tl`、DeepL `target_lang`
  （ZH/EN-US/JA/KO/FR/DE/ES/RU）、AI 提示词语言名。同语言翻转：目标与源相同
  时中文→英文、其余→中文；`auto` 为中文→英文、其余→中文。
- 划词历史 + 收藏 + 统计：`chrome.storage.local` 的 `wuglowHistory`
  （上限 200 条，含 source/result/srcLang/tgtLang/engine/fav/ts）与
  `wuglowStats`（translateCount / speakSourceCount / speakResultCount）。
  全文批量翻译只计 translateCount（按成功段数），不进划词历史。
- 划词弹窗：复制译文 / ☆收藏（可取消，★ 已收藏）/ 朗读原文 / 朗读译文 / ✕；
  朗读按源/目标语言 BCP47 选 `speechSynthesis` 语言并计统计。
- 工具栏 popup：当前引擎 + 目标语言、统计行、最近 5 条历史（★ 标记收藏）。
- options：目标语言扩展（同上）；历史条数/收藏/统计展示、导出历史 JSON
  （`wuglow-history.json`）、清空历史（确认弹窗，统计保留）。

## Windows 2.1.0（VERSION 2.0.0 → 2.1.0）

- 多语言目标：与扩展同一套识别/翻转/三引擎映射（`LANGS` / `detect_lang` /
  `resolve_target`）；主窗口目标语言下拉扩展为 auto + 8 语言（代码+中文名）。
  历史记录新增 `srcLang` / `tgtLang` 字段。
- 同语言润色取舍：原「同语言走 AI 润色」与「同语言翻转」冲突，翻转优先；
  润色保留为设置项 `polishSameLang`（默认关，开时同语言走润色、不翻转）。
- 朗读：主窗口按钮行 + 悬浮窗均有「读原文 / 读译文」；走 Windows SAPI
  （PowerShell `System.Speech`，文本经环境变量传入不拼命令），按文本语言
  culture 前缀选音色，无对应音色用默认音色。非 Windows 返回不可用并提示。
- 统计：`wuganfanyi-stats.json` 持久化 translateCount / speakSourceCount /
  speakResultCount；主窗口状态栏上方展示（含历史/生词本条数）。
  翻译成功（主窗口/悬浮窗各一次，多引擎对照按一次）计数，朗读成功发起计数。

## 双副本同步

- `edge-无感翻译/`：代码文件与 `browser-无感翻译/` 逐字节一致（README 仍为
  Edge 专属文案，已同步 v1.1.0 功能说明）。
- `~/workspace/translate-tools/browser-无感翻译/`：代码 + README 同步
  （图标保留该副本的真实 PNG，仓库副本为 `.b64`）。

## 验证（本机可验部分）

- `node --check`：background.js / content.js / popup.js / options.js 全过；
  manifest.json JSON 合法。
- `python3 -m py_compile windows-无感翻译/wuganfanyi.py` 通过。
- 语言逻辑单测（扩展 JS 与 Windows Python 同一组 11 例，结果一致）：
  中→英、英→中、日→中、韩→日、俄→中（翻转）、法→中（翻转）、德→中（翻转）、
  西→中（翻转）、英→中（目标英翻转）、中→英（目标中翻转）、英→日。
- Windows 润色开关：默认关 `is_polish_case=False`，开时同语言为 True；
  非 Windows `speak_text` 返回 False；`load_stats` 无文件时返回全 0。

## 未验 / 待真机

- 扩展未在 Chrome/Edge 真机加载验证（历史写入、收藏切换、朗读、导出下载、
  全文翻译多语言分组均待真机点验）。
- Windows 未在 Windows 真机运行（SAPI 朗读音色、悬浮窗按钮排布、统计文件
  落盘待真机）；本机为 Linux，只能编译 + 逻辑单测。
- 拉丁语系源语言识别为粗分（短句/单词可能误判为英文），只影响翻转与朗读音色，
  引擎侧源语言仍由引擎自判。

## 打包

- `~/workspace/Wuglow-extension-1.1.0.zip`（含解码后的真实 PNG 图标）
- `~/workspace/Wuglow-windows-2.1.0.zip`（wuganfanyi.py + README.md）
