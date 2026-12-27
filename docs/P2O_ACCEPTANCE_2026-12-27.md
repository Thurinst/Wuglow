# p2o 验收（2026-12-27）

问题：p2m 真机划词↔截图反复切，截图页仍乱：演示渐变区撑满下半，
开始按钮与单会话/三模式卡重叠压演示。

根因（两处叠加）：
1. scrollingPage 把 body.bottom 钉等于 doc.bottom，且 doc 高度 >= 滚动
   视口。内容矮于视口时纵向 NSStackView 被迫拉高，多余高度被塞给
   某个 arranged view，演示区被撑、后续行与演示重叠；切页重建后
   帧状态更不稳定。
2. GradientDemoView 用渐变层替换 root layer 并在 layout 改 root
   layer frame，换父视图时 AppKit 重置 root layer 几何，渐变绘制
   与 view frame 脱节。

修复：
- body 高度只由内容决定（bottom <= doc.bottom-24），doc 高度
  >= body+24 保证滚动范围；每个 arranged view 纵向 hugging/
  compression 均为 required，不被 stack 拉伸压缩。
- 渐变改为 sublayer，layout 只同步 sublayer frame；演示区固定
  340 高、纵向 required。
- 按钮行独立定高 34，顺序固定：演示区 → 按钮行 → grid2，
  任意次切页布局一致。划词页共用 scrollingPage/buttonRow，
  同步回归。
- 关于页开发包同步 2.3.0-p2o。

锁定不变：删除原位+确认弹窗、不做 AI 辅助/MCP/同步、未发布。
真机未验，不声称与原型一模一样。

真机验收：划词→截图→划词→截图反复切 5 次，截图页每次都是
标题/说明、340 渐变演示、开始按钮行、单会话/三模式两卡依次
排列无重叠；划词页例句+弹窗演示+两卡+演示按钮无重叠。
