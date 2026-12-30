# p3k 验收（2026-12-30，朗读音色合并 + 今日复习显隐真修）

## 朗读音色合并

背景（已核实）：DeepSeek 官方 TTS API 的 voice_id 只有
stella（海星，女声，默认）与 tide（暗潮，男声）；DeepSeek App
里另有贝壳、白浪共 4 种，但官方 API 未开放、无 voice_id，
不编造 id 猜测调用。

- 去掉美式/英式发音选项：设置 UI、文案、状态明示全删；
  朗读不再按口音过滤系统音色、不再做英美拼写变体转换；
  英文系统语音用系统默认 en 音色，中文用系统默认 zh-CN 音色。
  旧 englishAccent / speechVoice_zh / speechVoice_en 偏好键
  保留存储兼容，不再生效、不再展示，不删用户数据。
  TTS 缓存键语言只用 en/zh（不再含口音 locale）；
  p3k 前带 locale 的旧缓存自然失效，文件不删。
- 音色选择合并为一个下拉「音色选择」，选项依次：
  系统音色 / DeepSeek · 海星 stella（女声）/
  DeepSeek · 暗潮 tide（男声）/
  DeepSeek · 贝壳（官方 API 未开放）/
  DeepSeek · 白浪（官方 API 未开放）。
  后两项列出但禁用不可选。去掉原朗读引擎、DeepSeek 音色、
  系统音色中文/英文多个下拉，只留这一个选择 + 试听按钮。
  ProtoPopUpButton 原生菜单默认 autoenablesItems 会把禁用项
  重新启用，已加最小支持：setItems / setItemEnabled 关掉
  autoenablesItems 后 NSMenuItem.isEnabled=false 真正灰显不可选。
  无 DeepSeek Key 时海星/暗潮禁用并标注「需先添加 DeepSeek Key」；
  已选 DeepSeek 后 Key 被移除时保留选中显示（禁用项），
  朗读回退系统并明示，不静默改掉偏好。试听按当前选择播放。
  选中项由旧 speechEngine + deepSeekVoice 两键映射、写回同两键，
  升级不丢已选音色。
- 路由：选系统音色全部系统语音；选 DeepSeek 音色全部走
  DeepSeek（含英文单词/短语，不再强制系统）；失败/无 Key/
  超长回退系统并明示实际引擎（保留回退明示、点击重读、
  单条重新生成、音频缓存）。实际引擎文案去掉口音字样：
  「本次朗读：系统语音」/「本次朗读：DeepSeek 语音（在线）」。

## 今日复习显隐真修

机主真机反馈：p3j 声称修过，但开关关时记忆页仍显示今日复习。

根因（代码核查）：p3j 的显隐只靠对复习标题/卡片/加入按钮/
到期按钮设 isHidden。这四个视图带着 width==父 stack 与
defaultHigh 竖向抗压缩约束留在 NSStackView 里，隐藏折叠是
单点行为；且 applyReviewVisibility 在 buildUI 里第一次调用时
父 stack 尚未创建（只设了 isHidden），反馈行、第二步标题、
筛选标题文案又常驻提及今日复习——页面上始终能看到复习
相关框与文案，开关看起来没生效。开关存储键（showReview，
默认关）、设置页回填、切换通知本身无误。

真修：关时把复习标题+卡片整段从页面 stack 移出
（removeArrangedSubview + removeFromSuperview，整框不占位），
「加入今日复习」从详情 stack 移出、「到期复习」从快捷行
移出；开时按原位插回并补满宽约束。构建完成（父 stack
就位）后再应用一次，refresh 与开关切换通知走同一入口。
反馈行、第二步标题、筛选标题文案随开关变，关时不再提
今日复习。显隐判定抽为纯逻辑 ReviewVisibility（默认关、
存储缺失按关），单测覆盖。

## 单测

- 音色选择：顺序、五项标题、无 Key 标注与禁用、贝壳/白浪
  永不可选且无 voice_id、旧偏好映射。
- 路由：单词/短语跟随 DeepSeek 选择、系统选择不走 DeepSeek、
  无 Key/未开放音色/超长回退、实际引擎文案无口音字样、
  回退判定、缓存键语言不含口音。
- 今日复习显隐：默认关、关时三元素全隐、开时全显。

关于页开发包版本 p3k。未发布、不建 Release、不删用户数据。

真机待验：音色下拉五项与禁用灰显（有/无 Key 两态）、
贝壳/白浪点不动、试听随选择、选 DeepSeek 读英文单词走
DeepSeek、断网/无 Key 回退明示、今日复习开关关时记忆页
无复习框且不占位、开时恢复、深浅色。
