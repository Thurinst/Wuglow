# p2x 验收（2026-12-28）

颜色圆角统一 + 按下动效 + 黄框主题统一 + 英文发音口音，未发布，真机未验。

## 1 圆角/描边统一
- 圆角令牌五档（DesignSystem）：卡片 14 / 卡内内框 10 / 按钮 9 / 小按钮 7 / 行选中 8，散落硬编码收口到令牌。
- 卡片 masksToBounds 裁切，卡内直角内容不探出圆角外。
- 卡内内框改圆角裁切：记忆页详情/复习/画像滚动区（原系统 lineBorder 直角框）改 DynamicScrollView + innerRadius + card2 动态底 + 细描边；记忆词条表整表装进圆角内框容器；统计下钻表圆角裁切；主窗口 mem-hint/why-panel 内框半径统一 10。
- 白色描边变细：protoBorder 深色白 alpha .09→.055、浅色黑 .09→.07；描边线宽统一 hairline 0.75（卡片/徽标/chip/按钮/开关/弹窗）；统计选中卡边框 2→1.5；截图演示选框白描边 2→1.25、alpha .65。

## 2 按下动效（按下亮住、松开恢复）
- ProtoButton 已有按下高亮保留；新增 PressableCardButton 整卡覆盖层（统计四指标卡）、PressableTableView+PressableRowView 行按下 accent 亮底（记忆词条行/统计下钻行/历史行）、导航行按下亮底。均为 mouseDown 点亮、tracking 至松开恢复，不改选中/触发语义。

## 3 黄框区域主题统一（动态色）
- 记忆页表格：关系统交替色/系统表头/系统表底，自绘表头行（muted 11.5 半粗 + protoBorder 分隔线），行底偶行 card/奇行 card2、选中 accent 22%，与统计下钻表同口径；行高 28 与统计统一。
- 分隔线 NSBox 系统 separator 改 DynamicColorView protoBorder（主窗口字段分隔/卡内竖线/导航竖线、设置分区线）。
- 页头徽标改统一 badge 组件（去系统绿/橙 + cgColor 快照）；统计绿色说明改 protoGreen、选中边框 separator 改 protoBorder；历史角标 systemRed 改 protoRed；输入框底/边框改 inputBackground/protoBorder 动态色。

## 4 英文发音口音
- 设置「朗读」新增「英文发音」：美式（en-US，默认）/ 英式（en-GB），存 englishAccent，未知值回落美式。
- 系统英文音色按口音 locale 精确过滤（美式只列 en-US、英式只列 en-GB，en-AU 等不混入）；切口音自动重填下拉，原音色不匹配回落该口音系统默认；默认音色确定性选取（品质降序→identifier），不随系统地区漂移；试听按所选口音。
- DeepSeek 无 locale 参数：设置页 DeepSeek 音色行与英文发音行明示口音只对系统语音生效。
- 英文单词确定性：单个英文单词（含连字符/撇号）强制系统语音按所选口音朗读，不走 DeepSeek 生成式合成；长句走 DeepSeek 时音频缓存键带口音 locale，同文本复用同一份缓存。DeepSeek 引擎下口音/英文音色设置保持可用（单词仍生效）。
- 单测新增：口音默认值/回落/精确过滤、单词路由判定（Tests/main.swift）。

关于页开发包 2.3.0-p2x。

真机待验：深浅色下记忆表/详情内框无直角无色差、描边细而不消失；指标卡/导航/三表行按下亮住松开恢复；设置切英式后英文音色只剩 en-GB、单词试听英式、DeepSeek 引擎下单词仍系统英式、长句 DeepSeek 缓存复用。
