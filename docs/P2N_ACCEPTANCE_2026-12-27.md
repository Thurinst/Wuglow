# 2.3.0-p2n 验收说明（未发布，真机未验）

## 问题
划词页演示点「原文」读 brake，出现 bre、ba、brake 三段重启；译文偶尔同样。

## 根因（代码证据，SpeechService 旧实现）
1. 判忙靠 `synthesizer.isSpeaking`：utterance 已入队未开读时可能为 false，连点/重复触发叠入队列。
2. `stop()` 仅 `isSpeaking` 时才 `stopSpeaking`：已入队未开读的 utterance 取消不掉。
3. `didFinish/didCancel` 按 `speechString` 清 `currentText`：旧 utterance 迟到回调误清新请求状态，防重失效。
4. stop 后同 runloop 立即入队新 utterance，与异步取消竞态，新 utterance 被打断重启。
5. 预热入队静音 utterance，与第一次真实朗读竞态。
6. DeepSeek 回退与播放器回调无身份核对，旧播放器回调可清新状态（叠加风险）。

## 修复
- 新增纯逻辑 `SpeechGate` 单飞闸门（UILogic，可单测）：同文本（kind+语言+文本）朗读/下载中再触发不重启，手动点击计数照记；刚读完 0.6 秒内连点不重播，窗外可重听；不同文本 supersede；旧 id 回调不清新状态；active 估算过期防卡死；stop 后可立即重读。
- `cancelPlayback` 无条件 `stopSpeaking(at:.immediate)` 并取消 DeepSeek 在途请求、播放器、待入队任务；刚取消过系统 utterance 时延迟 150ms 再入队新朗读，延迟期可被新请求/stop 取消。
- delegate 回调按 utterance/播放器身份核对，旧回调直接忽略。
- DeepSeek 失败回退系统语音只发生一次且须 gate 仍 active，不与 DeepSeek 叠播。
- 预热不再入队静音 utterance，只预解析音色。
- 试听（系统/DeepSeek）同样走单飞闸门。
- 关于页同步「开发包 2.3.0-p2n」。

## 锁定不变
删除原位+确认弹窗；不做 AI 辅助/MCP/同步；未发布。

## 真机验收（待机主）
1. 划词页点原文：brake 只完整读一次；连点三下仍只读一次（计数照记）。
2. 点译文：制动器；刹车 只完整读一次；连点不叠。
3. 原文读到一半点译文：原文立即停，译文完整读一次。
4. 读完等 1 秒再点原文：可正常重听一次。
5. 弹窗/主窗口/记忆页朗读同上；Esc 能停。
