# p2z 验收（2026-12-28）

全部功能收尾（本地版，未推送、未发布，真机未验）。基线 p2y 本地版。
范围：统计/记忆/灵魂/身份/设置/关于残留系统色与直角框、按钮动效覆盖、
TTS 缓存失效入口、回退可见。关于页开发包 2.3.0-p2z。

## 1 残留系统色 / 直角框清零（代码核查）

- 新增原型组件（DesignSystem）：`ProtoSegmentedControl`（替代
  NSSegmentedControl 系统灰胶囊：card2 轨、选中 accent、按下亮住、
  ←/→ 键盘切换）、`ProtoPopUpButton`（替代 NSPopUpButton 系统灰 bezel：
  card2 底 + protoBorder 细描边 + controlRadius 圆角 + ⌄，菜单仍原生弹出）、
  `fieldContainer`（替代 NSTextField 系统 bezel 直角框：input 动态底 +
  protoBorder + innerRadius 圆角容器内嵌无边框字段，placeholder faint 色）。
- 统计页：时间分段换 ProtoSegmentedControl；下钻行圆角 6 硬编码收口
  rowRadius；单元格文字系统 label/secondary 改 protoText/mutedText。
- 记忆页：全部 NSButton rounded 系统灰按钮（检索/快捷/复习/详情/候选/
  导出/画像/更多/排除）换 ProtoButton（加入今日复习 primary）；
  采集/检索系统复选框（蓝勾）换 ProtoSwitch + setRow 标题；
  四个筛选/候选下拉换 ProtoPopUpButton；搜索/最低次数/排除 App 输入框
  换 fieldContainer；纠错对话框字段/领域下拉同换；secondaryText 全改 mutedText。
- 灵魂页：四项说话方式分段换 ProtoSegmentedControl。身份/关于页本已
  ProtoButton + detailRow，本轮无系统控件残留（关于页版本号同步 p2z）。
- 设置页：七个下拉换 ProtoPopUpButton；Key/地址/模型等字段行统一经
  row() 包 fieldContainer；试听/显示 Key/保存（primary）/快捷键录制钮
  换 ProtoButton；hint/状态文字 secondaryLabelColor 改 mutedText；
  排除名单对话框字段换 fieldContainer。
- 主窗口/弹窗顺带：语言下拉、历史搜索框（NSSearchField 系统胶囊→
  fieldContainer）、交换钮、弹窗纠正/追问输入框同换；弹窗状态行
  tertiaryLabelColor 改 faintText。
- 设计令牌收口：text/secondaryText/tertiaryText/separator/error/
  fieldBackground/placeholderText 不再映射系统色，改 protoText/mutedText/
  faintText/protoBorder/protoRed/inputBackground/faintText；截图选框
  controlAccentColor 改 accent。grep 核查：TranslateApp 内无
  systemRed/Green/Blue、labelColor 系、bezelStyle、checkbox、
  NSSegmentedControl()/NSPopUpButton()/NSButton(title:) 残留
  （仅注释与令牌定义处提及）。NSAlert 系统对话框按钮保留系统样式（系统弹窗）。

## 2 按钮动效覆盖

- 新增 `PressablePlainButton`（按下 accent 浅底圆角亮住、松开恢复）：
  历史工具栏图标钮（iconButton）、次要/图文按钮、删除/清空
  （GuardedDeleteButton，红色改 protoRed）、弹窗关闭钮、划词「译」小钮。
- ProtoSwitch 按下亮住（pressedBackground）再切换；ProtoSegmentedControl
  按下段亮住；ProtoPopUpButton 按下亮住、菜单关闭恢复。
- 已有覆盖不变：ProtoButton、统计指标卡、导航行、三表行（记忆/下钻/历史）、
  弹窗对照行。至此全 App 可点控件均有按下反馈（NSAlert 系统按钮除外）。

## 3 TTS 缓存失效入口

- 设置「朗读」卡新增「DeepSeek 音频缓存」行：显示已缓存段数/占用
  （`ttsCacheStats` + `TTSCacheSummary` 文案，空缓存明示暂无），
  「清除缓存重新合成」按钮（danger）点击先确认弹窗（说明下次重新合成
  联网收费、不影响历史/记忆/统计），确认后清内存+落盘全部 WAV
  （`clearTTSCache` 返回删除数）并在状态行回报。首次合成读错不再长期复用。
- 无缓存时点清除只提示暂无，不弹确认。

## 4 回退可见（不再静默切换发音体系）

- `SpeechFallbackReason`（UILogic 纯逻辑）：请求失败/播放失败/无 Key/
  超 2000 字/试听失败五类，文案均明示「已改用系统语音」实际来源。
  英文单词强制系统语音是既定确定性路线（设置页已明示），不发提示。
- SpeechService 在回退发生时发 `.speechDidFallbackToSystem` 通知；
  三处界面接住显示：划词弹窗操作行下琥珀色明示行（默认隐藏、新一轮
  划词清除、出现时 resizeToContent 顶边生长）、主窗口状态行、
  设置页朗读卡状态行（试听失败在此可见）。
- 重试后仍失败时区分：有音频播不出=播放失败，无音频=请求失败。

## 5 单测

- Tests/main.swift 新增：回退判定五项（无 Key/超长明示、单词路线/
  系统引擎/正常路径不提示）、回退文案含系统语音、缓存统计文案空/有。
- 本机无 Swift 工具链，未能本地编译/跑单测；CI（macOS）待推送后验证，
  本轮按要求不推送。

## 真机待验

- 深浅色各看统计/记忆/灵魂/设置：分段/下拉/输入框无系统灰、无直角、
  描边细而不消失；下拉菜单弹出与选中回填正常；输入框聚焦打字/placeholder 可读。
- 记忆页开关行、按钮行窄窗不截断成歧义、长按钮名截断可辨；
  设置字段行窄窗收缩、Key 字段留空保持不变语义不变。
- 按下动效：历史图标钮/删除/关闭/「译」/开关/分段/下拉按下亮住松开恢复，
  不误触发、不抢焦点（弹窗关闭钮 Esc 仍关）。
- TTS：设置页缓存段数与 TTSCache 目录一致；清除后目录 WAV 清空、
  下次长句重新合成（联网）；断网/无 Key/超长朗读时弹窗与主窗口
  明示已改用系统语音；单词朗读不刷提示；DeepSeek 试听失败设置页明示。
- p2y 待验项仍待真机（展开四分区、置顶、纠正、追问、对照切换、
  深浅即时刷新、四边避让、连续划词），本轮未动其逻辑。

CI retrigger: runner cancelled attempt 1 (no steps), re-push 2026-12-28.
