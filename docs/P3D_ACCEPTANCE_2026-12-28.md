# P3D 验收（2026-12-28）记忆页闪退 P0

## 崩溃证据
- 机主 Mac 崩溃日志 `无感翻译-2026-12-28-223912.ips`（22:39，p3c）。
- 异常链：`_changeWindowFrameFromConstraintsIfNecessary` → didResize 通知 →
  `windowDidResize` → `applySidebarCollapse` → `enforceMinWindowSize` →
  同步 `setFrame` → `setNeedsLayout` → `_postWindowNeedsLayout` 抛异常闪退。
- 根因：p3c 在布局周期内同步改窗口 frame，触发 AppKit 布局递归。

## 修复
- `windowDidResize` 只排队下一 runloop 合并钳制，绝不同步 setFrame。
- 切页不再同步强制布局/恢复 frame；异步恢复且不低于最小尺寸。
- 内容区最小宽高约束与窗口 minSize 同值（1080×640），页面 intrinsic
  尺寸不得把窗口拉窄；侧栏固定 216 不折叠保持。
- 关于页开发包 2.3.0-p3d。

## 真机验收（待机主）
- 打开「我的记忆」不闪退，窗口不小于 1080 宽，侧栏图标+文字都在。
- 九页来回切不闪退、不变窄；手动拖窗不小于最小尺寸。
- 未发布 2.3.0。
