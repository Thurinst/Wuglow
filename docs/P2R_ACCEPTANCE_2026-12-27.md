# p2r 验收说明（2026-12-27）

基准：wuglow-identity-memory-soul-prototype.html 深/浅变量逐项提取
（window #1e2026/#f6f6f8、sidebar #23252d/#ececf0、card #282a33/#fff、
card2 #2f313c/#f0f0f4、border rgba .09、btn padding 8/16 圆角 9、
set-row padding 13、卡 padding 18/20 圆角 14）。未完成视觉验收。

## 系统性根因与修复
- 按钮满宽：vStack/cardStack/记忆 buttonRow 强制等宽 → 按钮/开关固有宽靠左，
  ProtoButton 自绘 demo 样式（card2 底+边框+9 圆角，宽=文字+32）。
- 文字靠上：badge/chip/截图胶囊 NSTextField 固定高 → 容器动态色+标签居中；
  setRow/detailRow 高度等式化，关于 detail 大空白消除。
- 背景变灰：pageContainer 无底色浮在系统灰上 → 全页 --window 底；
  卡边框改 protoBorder alpha；badge/chip 动态色不冻结深浅。
- 统计内表截滚轮 → 高度随行数、外层统一滚动；chips 文字居中。
- 设置分类：通用（开机自启/自动更新/状态栏）→ 划词触发·触发方式 →
  划词触发·弹窗与历史 → 其余按 demo 顺序；开机自启不再沉底。
- 记忆页补 demo 段：系统对你的了解（画像规划中不编造）→ 待你确认 →
  候选 → 待确认 AI 建议（规划中无假数据）。
- 身份页底线改标题+说明+锁定徽标行；身份信息卡内说明+去调灵魂/去看记忆。
- 灵魂保存按钮字宽（不再满宽）。

## 朗读碎读根因与修复
无按钮双绑。主因：空闲/刚读完也无条件 stopSpeaking，异步取消打中新词
（Succe）；150ms 延迟窗二次点击绕过屏障；旧 didCancel 同步回调清新闸门；
key 含 kind/大小写致同词交替 supersede。修复：仅确有 utterance 才 stop、
先清身份、250ms 取消屏障继承剩余延迟、回调捕获 gate id、key 归一化
（lang+小写去尾标点）、系统语音估算时长不再 +15。

## 未还原/保留
音标词性无数据源不编造；弹窗收藏未做；AI 辅助/画像规划中不伪装；
删除原位确认弹窗无锁；检查辅助功能权限为真实功能保留。未发布。
