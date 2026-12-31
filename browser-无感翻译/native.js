// Native Messaging 客户端（架构文档 §5.2）：连桌面 App 的
// com.wuglow.desktop host，把翻译/收藏事件写进桌面 L0。
// 由 background.js 以 importScripts 载入，运行在 Service Worker 里。
//
// 设计：outbox 队列优先。事件先落 chrome.storage.local 队列
// （上限 1000 条，FIFO 丢最旧），再异步补发；host 确认（ok）后
// 才从队列删除。桌面未运行/未安装时事件暂存本地，不假装已同步，
// UI 经 getNativeStatus 明示"未连接桌面 App，记忆暂存本地"。
// 同一事件重发沿用同一 idempotency_key，桌面靠它去重。

const WUGLOW_NATIVE_HOST = 'com.wuglow.desktop';
const WUGLOW_QUEUE_KEY = 'wuglowEventQueue';
const WUGLOW_QUEUE_DROPPED_KEY = 'wuglowEventQueueDropped';
const WUGLOW_DEVICE_KEY = 'wuglowDeviceId';
const WUGLOW_QUEUE_MAX = 1000;
const WUGLOW_HELLO_TIMEOUT_MS = 3000;
const WUGLOW_SEND_TIMEOUT_MS = 5000;
const WUGLOW_RECONNECT_MIN_INTERVAL_MS = 5000;

const wuglowNative = {
  port: null,
  connected: false, // hello 成功才算连上
  connecting: null, // 进行中的连接 Promise，避免并发重复连
  helloResult: null, // 桌面回的核心版本/登录用户/能力集
  lastError: '',
  lastAttemptAt: 0,
  pending: new Map(), // 请求 id -> { resolve, reject, timer }
  queueChain: Promise.resolve(), // 串行化队列读写，避免 storage 竞态
  flushing: false,
};

function wuglowUuid() {
  if (crypto?.randomUUID) return crypto.randomUUID();
  // 兜底：非安全上下文等极端情况
  return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, (c) => {
    const r = (Math.random() * 16) | 0;
    return (c === 'x' ? r : (r & 0x3) | 0x8).toString(16);
  });
}

async function wuglowDeviceId() {
  const s = await chrome.storage.local.get(WUGLOW_DEVICE_KEY);
  if (s[WUGLOW_DEVICE_KEY]) return s[WUGLOW_DEVICE_KEY];
  const id = wuglowUuid();
  await chrome.storage.local.set({ [WUGLOW_DEVICE_KEY]: id });
  return id;
}

function wuglowBrowserName() {
  const ua = navigator.userAgent || '';
  if (/\bEdg\//.test(ua)) return 'edge';
  if (/\bChrome\//.test(ua)) return 'chrome';
  return 'chromium';
}

// ---------- 离线队列（storage.local，串行读写） ----------

function wuglowQueueOp(fn) {
  const run = wuglowNative.queueChain.then(fn, fn);
  wuglowNative.queueChain = run.then(() => {}, () => {});
  return run;
}

async function wuglowReadQueue() {
  const s = await chrome.storage.local.get({ [WUGLOW_QUEUE_KEY]: [], [WUGLOW_QUEUE_DROPPED_KEY]: 0 });
  return {
    queue: Array.isArray(s[WUGLOW_QUEUE_KEY]) ? s[WUGLOW_QUEUE_KEY] : [],
    dropped: Number(s[WUGLOW_QUEUE_DROPPED_KEY]) || 0,
  };
}

// events: [{ idempotency_key, ts, payload }]，超上限丢最旧并计数（不静默丢）。
async function wuglowEnqueueEvents(events) {
  if (!events.length) return { queueLength: 0, dropped: 0 };
  return wuglowQueueOp(async () => {
    const { queue, dropped } = await wuglowReadQueue();
    queue.push(...events);
    let droppedNow = 0;
    if (queue.length > WUGLOW_QUEUE_MAX) {
      droppedNow = queue.length - WUGLOW_QUEUE_MAX;
      queue.splice(0, droppedNow);
    }
    const totalDropped = dropped + droppedNow;
    await chrome.storage.local.set({
      [WUGLOW_QUEUE_KEY]: queue,
      [WUGLOW_QUEUE_DROPPED_KEY]: totalDropped,
    });
    return { queueLength: queue.length, dropped: totalDropped };
  });
}

async function wuglowQueueStatus() {
  const { queue, dropped } = await wuglowReadQueue();
  return { queueLength: queue.length, dropped };
}

// ---------- 连接与消息 ----------

function wuglowRejectAllPending(message) {
  for (const [, p] of wuglowNative.pending) {
    clearTimeout(p.timer);
    p.reject(new Error(message));
  }
  wuglowNative.pending.clear();
}

async function wuglowSendEnvelope(type, payload, timeoutMs) {
  const deviceId = await wuglowDeviceId();
  const id = wuglowUuid();
  const envelope = {
    v: 1,
    id,
    type,
    ts: Math.floor(Date.now() / 1000),
    device_id: deviceId,
    client: 'browser_extension',
    payload,
  };
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      wuglowNative.pending.delete(id);
      reject(new Error(type + ' 等待桌面响应超时'));
    }, timeoutMs);
    wuglowNative.pending.set(id, { resolve, reject, timer });
    try {
      wuglowNative.port.postMessage(envelope);
    } catch (e) {
      clearTimeout(timer);
      wuglowNative.pending.delete(id);
      reject(e);
    }
  });
}

// 连 host 并 hello 握手。失败不抛错，返回 false 并记 lastError，
// 调用方据此走本地暂存。force=true 时绕过重连节流（状态查询用）。
async function wuglowConnectNative(force) {
  if (wuglowNative.connected && wuglowNative.port) return true;
  if (wuglowNative.connecting) return wuglowNative.connecting;
  const now = Date.now();
  if (!force && now - wuglowNative.lastAttemptAt < WUGLOW_RECONNECT_MIN_INTERVAL_MS) {
    return false;
  }
  wuglowNative.lastAttemptAt = now;
  wuglowNative.connecting = (async () => {
    try {
      const port = chrome.runtime.connectNative(WUGLOW_NATIVE_HOST);
      wuglowNative.port = port;
      port.onMessage.addListener((msg) => {
        if (!msg || typeof msg.id !== 'string') return;
        const p = wuglowNative.pending.get(msg.id);
        if (!p) return;
        wuglowNative.pending.delete(msg.id);
        clearTimeout(p.timer);
        if (msg.ok) p.resolve(msg.result || {});
        else {
          const err = new Error(msg.error?.message || '桌面返回错误');
          err.code = msg.error?.code || 'internal';
          err.retryable = msg.error?.retryable === true;
          p.reject(err);
        }
      });
      port.onDisconnect.addListener(() => {
        const lastError = chrome.runtime.lastError?.message || '';
        if (wuglowNative.port === port) {
          wuglowNative.port = null;
          wuglowNative.connected = false;
          wuglowNative.helloResult = null;
          if (lastError) wuglowNative.lastError = lastError;
        }
        wuglowRejectAllPending(lastError || '与桌面 App 的连接已断开');
      });
      const result = await wuglowSendEnvelope('hello', {
        extension_version: chrome.runtime.getManifest().version,
        browser: wuglowBrowserName(),
        device_id: await wuglowDeviceId(),
      }, WUGLOW_HELLO_TIMEOUT_MS);
      wuglowNative.connected = true;
      wuglowNative.helloResult = result;
      wuglowNative.lastError = '';
      return true;
    } catch (e) {
      wuglowNative.connected = false;
      wuglowNative.helloResult = null;
      wuglowNative.lastError = String(e.message || e);
      try { wuglowNative.port?.disconnect(); } catch (_) { /* 已断开 */ }
      wuglowNative.port = null;
      return false;
    } finally {
      wuglowNative.connecting = null;
    }
  })();
  return wuglowNative.connecting;
}

// 补发队列：逐条发、确认后才删。可重试错误（断开/超时/限流）停在队首
// 等下次；不可重试错误（参数不合法等）丢弃该条并计数，避免毒丸堵死队列。
async function wuglowFlushQueue() {
  if (wuglowNative.flushing) return;
  wuglowNative.flushing = true;
  try {
    if (!(await wuglowConnectNative(false))) return;
    for (;;) {
      const head = await wuglowQueueOp(async () => (await wuglowReadQueue()).queue[0] || null);
      if (!head) return;
      try {
        await wuglowSendEnvelope('event.record', head.payload, WUGLOW_SEND_TIMEOUT_MS);
      } catch (e) {
        if (e.retryable || !e.code) {
          // 无 code 多为断开/超时：保留队首，下次再补发
          wuglowNative.lastError = String(e.message || e);
          return;
        }
        // 桌面明确拒绝且不可重试：丢弃并计数，不堵队列
        await wuglowQueueOp(async () => {
          const { queue, dropped } = await wuglowReadQueue();
          const idx = queue.findIndex((q) => q.idempotency_key === head.idempotency_key);
          if (idx >= 0) queue.splice(idx, 1);
          await chrome.storage.local.set({
            [WUGLOW_QUEUE_KEY]: queue,
            [WUGLOW_QUEUE_DROPPED_KEY]: dropped + 1,
          });
        });
        continue;
      }
      await wuglowQueueOp(async () => {
        const { queue } = await wuglowReadQueue();
        const idx = queue.findIndex((q) => q.idempotency_key === head.idempotency_key);
        if (idx >= 0) queue.splice(idx, 1);
        await chrome.storage.local.set({ [WUGLOW_QUEUE_KEY]: queue });
      });
    }
  } finally {
    wuglowNative.flushing = false;
  }
}

// 记录 L0 事件（payload 已由 background 按 §5.2 构造）。
// 先入队再异步补发，不阻塞翻译/收藏的响应。
async function wuglowRecordEvents(payloads) {
  const events = payloads.map((payload) => ({
    idempotency_key: payload.idempotency_key,
    ts: Math.floor(Date.now() / 1000),
    payload,
  }));
  const status = await wuglowEnqueueEvents(events);
  wuglowFlushQueue().catch(() => {});
  return status;
}

// UI 状态：主动探一次连接（节流内用缓存结果），连上顺带补发队列。
async function wuglowNativeStatus() {
  const connected = await wuglowConnectNative(false);
  if (connected) wuglowFlushQueue().catch(() => {});
  const { queueLength, dropped } = await wuglowQueueStatus();
  return {
    connected,
    coreVersion: wuglowNative.helloResult?.core_version || '',
    queueLength,
    dropped,
    lastError: connected ? '' : wuglowNative.lastError,
  };
}
