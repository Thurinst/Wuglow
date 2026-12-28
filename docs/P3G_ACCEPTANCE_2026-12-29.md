# p3g 验收：本地备份 V1（阶段 C）

日期：2026-12-29。依据 `BACKUP_FORMAT_SPEC.md` + `LOCAL_BACKUP_V1.md`。
不发布 2.3.0；候选包 `Wuglow-2.3.0-p3g.zip` 放下载文件夹。

## 实现

- 核心 `mac-无感翻译/TranslateApp/Data/LocalBackup.swift`（Foundation+SQLite，
  数据层单测可跑）：ZIP（store 写、store/deflate 读，路径穿越/符号链接/
  重复/超限拒绝）、manifest.json、SHA256SUMS 双重校验、settings 37 键
  允许清单（机密键整包拒绝、枚举/快捷键校验）、history.json 原样拷贝与
  条数复核、DB Online Backup 快照 + integrity_check + schema 版本门禁
  （高版本拒绝、低版本暂存区迁移）、磁盘空间预检。
- 三模式：覆盖恢复 / 合并导入（逐表规则 §7.2：词形五层映射、事件只追加
  幂等、rejected 胜 pending、排除名单并集+隐私删除、派生不导入缓存清空、
  history 按原文合并收藏取或超 500 截断报告、settings 只补缺失且
  clipboardWatch 不自动开启）/ 选择性（每类别独立合并/覆盖/跳过）。
- 预览：只读校验后展示时间/版本/各类别计数/警告，确认后才写入。
- 回滚：导入前自动回滚点（保留 3 个），执行失败自动恢复；设置页可手动
  恢复到导入前状态（恢复本身再存现状）。clipboardWatch=true 覆盖导入
  二次确认；报告列待补填 API Key；导入后重开数据层、重算派生、重生成
  markdown、刷新历史与设置、同步开机自启。
- 设置页新增「备份与恢复」卡：导出备份… / 导入备份… / 查看回滚点… /
  上次导出时间。HistoryStore 截断改收藏全保留。

## 单测（Tests/main.swift 新增 p3g 段）

导出不含机密值、预览计数、篡改载荷哈希拒绝、settings 机密键拒绝、
合并并集+幂等（重复合并事件不增）、clipboardWatch 合并不自动开、
选择性只覆盖设置、覆盖恢复+待补 Key 报告、手动回滚、历史合并上限
保收藏、允许清单 fail-closed 与枚举校验。

## 未做/边界

- ZIP 写入为 store 无压缩（合法 ZIP，体积约等于载荷）；读取兼容 deflate。
- 不加密（V2 预留）、不含 API Key/TTS 缓存/系统权限（manifest 明示）。
- 真机验收待机主：导出→覆盖/合并/回滚全流程与设置页视觉。
