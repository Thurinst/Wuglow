# p2w 验收（2026-12-27）

统计下钻表（听过原文黄框）修复，未发布，真机未验。

根因：NSTableView 系统表底 + usesAlternatingRowBackgroundColors 在深色下刷近黑带，与卡片 --card 不一致；表头系统底色同理；高度公式 rows*24+28 且滚动区 bottomInset 20 吃掉可见高，末行被裁半行。

修复：表与滚动区透明透出卡片底；关系统交替色，自定义行偶行 --card / 奇行 --card2、选中 accent 22% 浅底圆角 6；系统表头移除改自绘「内容/明细」行；行高 28、intercellSpacing 0、高度恰为 min(rows,12)*28，超过 12 行才出纵滚；关于页开发包 2.3.0-p2w。

真机待验：深浅色下钻表无黑带、末行完整、选中态浅蓝且文字可读、>12 行可滚。

追加：关于页 detail 卡三行大空白。根因 detailRow 行高只有 >= 约束，stack 把多余高度塞进行容器。修复行高钉死内容+26、cardStack 行纵向 hugging required，行距按 demo 紧凑。
