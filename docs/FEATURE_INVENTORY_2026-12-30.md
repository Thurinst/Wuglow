# 功能盘点 2026-12-31（p3n）→ 2027-01-02 更新（未做清单 A/B/C + 本轮实施）

## 2027-01-02 未做清单分类（hudie「继续」后盘点）

### A 可直接实施（不需 hudie 决策/账号/付费/发布）

2027-01-02 上午已实施并推送（commit 2a3b174，未真机）：
1. **core L2 ID 与 Mac 对齐**：`memory_point_id` 改为 Mac
   `memoryPointID` 同式 `l2:`+SHA256(term_id|type) 前 24 位
   （types 新增无依赖 `sha256_hex`，FIPS 向量单测）；旧格式
   `l2:{term_id}|{type}` 行开库时自动迁移（候选/已掌握保留内容，
   冲突行去重，幂等）。此前 core/README 明记的接管同一
   memory.db 前置差距已消除。
2. **core MD 导出**（此前「MD 导出未做」）：memory crate 新增
   `markdown.rs`，镜像 Mac `MemoryMarkdown.swift` 三文件
   （MEMORY/STYLE/PROFILE）结构与空状态/弱信号口径；数据只来自
   L0/L1/L2+glossary，corrections/domains/user_preferences 表
   存在时才读（共享 Mac db），不存在写空状态不编造；
   `context_text` 不导出；检索开关关只出说明；原子写文件。
   差异如实：日期 UTC（Mac 本地时间）；无到期复习节（复习入口
   已按机主令移除，core 无 next_review 语义）；难记候选按 L2
   弱信号点判定。
3. **Windows 壳接共享核心 TTS**（此前 Edge/DeepSeek「预留未接通」）：
   windows-tauri 依赖 core `wuglow-tts`/`wuglow-types`，
   `edge:*`/`deepseek:*` 经核心合成返回音频字节前端播放；
   DeepSeek Key 门控——仅 api_base 指向 deepseek.com 时才从
   Credential Manager 取 `api_key`，防其他厂商 Key 误发；
   内置目录英式 Sonia/Ryan（已下架）换 Hollie/Oliver、补云希，
   与 Mac p3o 定版一致，`available=true`。`api:*` 识别音色
   合成仍未接（见下）。

2027-01-02 晚续做已实施（本地完成、待推送、未真机）：
4. **core 本地备份**：新 crate `wuglow-backup`，对齐
   BACKUP_FORMAT_SPEC（ZIP/manifest/SHA256/三模式/回滚点3个/
   机密键整包拒绝/context 剥离），23 单测。差异：core 库
   schema 未接管 Mac 24 表 v3，database 类别跨端不可互通
   （history/settings/markdown 双向互通），强行导入写入前拒绝。
5. **`api:*` 音色合成**：设置模型加 tts_model/secret_ref（Key
   不进 JSON），core OpenAI 兼容 /audio/speech、tag 绑定防错发
   Key、未识别模型/音色明示不编造，native-host 多 endpoint，
   Windows 壳接通。真实厂商未调用（loopback mock 验）。
6. **wuglow-privacy + wuglow-core 门面 + sync.state**：分端
   敏感名单判定纯函数、门面组装六 crate、native-host 经门面
   执行，sync.state 本地真快照（无 synced 假状态、云未部署明示）。

A 类剩余（可做未做）：
- Mac M1 FFI 接入纯逻辑（架构 §8 UniFFI；改 Mac 构建链，
  需 CI macos + 真机验证，风险中，单独一轮做）。

### B 需 hudie 决策或本人操作

- 云同步生产部署：本人建 CloudBase/Supabase 环境+域名/发信/密钥
  （不代注册）；部署后契约复验。
- 远程 MCP：部署形态（隧道/自托管）+鉴权决策（MEMORY_V2 §12/§21）。
- 向量检索：阶段四，需 embedding 来源（本地模型/API 付费）决策
  + A/B 收益验证。
- 主动推送/digest：默认关，开启与频率需机主定。
- 公式校准（salience/difficulty/retention/confidence）：需真实
  复习/纠正标签回测，无数据不校准、不宣称掌握。
- Windows 代码签名证书（付费）、扩展上架（隐私政策页+审核）、
  Edge TTS 商业条款（Azure Speech 官方通道评估，付费）。
- 真机验收积压：p3o Edge 美英出声/API 音色识别、统计/记忆/
  弹窗全链、Windows UIA/截图/OCR/OneCore、扩展 1.2.0 加载。

### C 已裁决不管/保留

- DeepSeek 贝壳/白浪：官方 API 未开放，hudie 说不管，不编造 id。
- 正式发布 2.3.0 / 建 Release：hudie 说不管（发布门禁另行放行）。
- 云同步保留现状不删、生产部署先保留（2026-12-30 裁决）。
- 云端记忆：仅预留（阶段 F），未批准不实施。
- copy 历史清理：暂不批准删除。
- Mac UI 迁 Tauri（架构 M4）：默认不做。

## 本轮证据（2027-01-02）

- core `cargo test`：44 → 51 项全过（types +1 SHA256 向量；
  memory +6：L2 ID 对齐/旧 ID 迁移/MD 渲染/检索关/空库写文件/
  日期）。CI 未跑（未推送），真机未验。
- Windows：`cargo check --target x86_64-pc-windows-msvc --tests`
  结果见本轮报告；Linux 本地建 Tauri 缺 gdk-3.0 系统库跑不了
  单测，speech 纯函数单测待 Windows CI/真机跑。Edge/DeepSeek
  实际出声未验（非官方端点+需真机）。
- 未发布、不建 Release、commit 不带 [release]（本轮未 commit/
  未推送，推送清单见报告）。

---

# 功能盘点 2026-12-31（p3n）（原文保留）

本轮做完（p3n）：
- 截图动态选区/定点预设：框选后拖动调整+实时OCR翻译预览、保存定点一键截取、设置模式/预设（P3N_ACCEPTANCE_2026-12-31.md）
- 记忆补齐：L2记忆点提炼、L3画像快照落库、注入独立开关、AI辅助真开关、标记已掌握、本地周报摘要
- 云同步保留现状不删

此前做完：
- Success 朗读截断修复（句末标点+缓存v2+时长校验重试）
- 人设/记忆双卡缩小，点击查看 STYLE.md/MEMORY.md 真实内容（不切页，弹窗内可进修改/管理）
- AI 辅助记忆候选：手动触发、高频词条发已配置 AI、提议进待确认、确认才生效
- 画像卡真实数据（弱信号证据摘要，不再规划中）
- 本地 MCP 只读服务 tools/wuglow-mcp.py（read_memory_md/search_terms/memory_stats，已本地协议自测）

已实现待真机：云同步本地联调（localhost 地址已支持，本地后端 cloud-sync/ 13用例）、本地备份三模式、统计/记忆/弹窗全链。

阻塞/未做（如实）：
- 云同步生产部署：需机主本人建 CloudBase/Supabase 环境（不代注册），未授权正式部署。
- DeepSeek 贝壳/白浪音色：官方 API 未开放，无 voice_id。
- 正式发布 2.3.0：未授权。
