# p3o 验收（2027-01-01，Mac 接入 Edge TTS 美英音色）

## 本轮做完

1. 音色列表（单一下拉，顺序定版）：Edge 美式 Aria/Guy、英式
   Hollie/Oliver、中文晓晓/云希 → DeepSeek 海星 stella / 暗潮
   tide（贝壳/白浪官方 API 未开放，禁用不编造 id）→ 系统音色 →
   API 自动识别音色。
   - Edge 英式用现行目录 Hollie/Oliver：2027-01-01 实查 Edge
     voices list（309 项），en-GB 仅此两项，旧 Sonia/Ryan 已不
     在目录；en-US Aria/Guy、zh-CN 晓晓/云希均在目录。
2. Edge 合成：非官方 read-aloud WebSocket 端点
   （Sec-MS-GEC + SSML + audio-24khz-48kbitrate-mono-mp3），
   无需 Key。选英文 Edge 音色读中文自动换同性别中文 Edge 音色
   （反之换美式），实际音色在状态行明示。
3. 失败回退明示：Edge 端点失败/限流/变更、API 合成失败、无
   Key、超 2000 字，一律回退系统语音并明示原因
   （「Edge 朗读失败（非官方端点可能限流或变更），已改用系统
   语音」等），不静默切换；失败先重试一次再回退。试听同样。
4. 新增 API 自动识别音色：保存 API 地址/Key 后自动识别并加入
   下拉（也可点「识别 API 音色」手动重识别）。OpenAI 官方无
   列表接口，用官方声明目录（alloy/ash/ballad/coral/echo/
   fable/nova/onyx/sage/shimmer/verse）；其他 OpenAI 兼容服务
   依次探 `{base}/audio/voices`、`{base}/voices`。识别不到明示
   「该 API 未提供音色列表接口」，不编造音色。API 音色合成走
   `POST {base}/audio/speech`（model tts-1，mp3）。
5. 缓存：Edge/API mp3 与 DeepSeek wav 同入 TTSCache（同文本
   同音色复用、发音一致），统计/清除含两种格式；单条重新生成
   对三种在线引擎均可用。
6. 偏好迁移：新键 voiceSelectionID；旧 speechEngine/deepSeekVoice
   自动迁移不丢已选；全新安装默认 Edge 美式 Aria。备份白名单
   同步新增三键。关于页开发包版本 p3o。

## 证据与未验

- Edge voices list 本轮实查成功（HTTPS，309 项）；WebSocket
  合成在本机经代理实测超时，未实证出声，须真机验：选英式
  Hollie 读英文、美式 Aria 读英文、中文晓晓读中文、断网/
  端点失败时回退系统并明示。
- API 自动识别须真机验：填 OpenAI Key 后列表出现 API 音色；
  填无音色接口的服务商（如 DeepSeek）明示未识别到。
- 单测新增 p3o 目录顺序/路由/Edge 协议/API 解析断言，CI 实跑
  结果见本轮报告。未发布 2.3.0、不建 Release。
