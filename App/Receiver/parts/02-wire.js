/* DashCast receiver — part 2/3: WebSocket client, JSON protocol, binary frames. */

function wsURL() {
  var proto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
  var key = '';
  var search = window.location.search || '';
  if (search.length > 1) {
    var pairs = search.substring(1).split('&');
    for (var i = 0; i < pairs.length; i += 1) {
      var kv = pairs[i].split('=');
      if (kv[0] === 'k' && kv.length > 1) { key = '&k=' + encodeURIComponent(decodeURIComponent(kv[1] || '')); }
    }
  }
  return proto + '//' + window.location.host + '/ws' + (key ? '?key=' + key.substring(3) : '');
}

function sendJSON(obj) {
  if (!state.ws || state.ws.readyState !== 1) { return false; }
  try {
    state.ws.send(JSON.stringify(obj));
    return true;
  } catch (e) {
    return false;
  }
}

function sendHello() {
  var screen = window.screen || {};
  sendJSON({
    type: 'hello',
    v: 1,
    ua: navigator.userAgent,
    screen: {
      w: screen.width || window.innerWidth,
      h: screen.height || window.innerHeight,
      scale: window.devicePixelRatio || 1
    },
    codec: ['h264'],
    audio: !state.muted,
    features: ['webcodecs', 'mse', 'quality', 'keyframe']
  });
}

function requestKeyframe(manual) {
  var t = now();
  if (!manual && t - state.lastKeyRequestAt < KEY_REQUEST_MIN_MS) { return; }
  state.lastKeyRequestAt = t;
  if (sendJSON({ type: 'keyframe' }) && manual) { toast('已请求关键帧'); }
}

function connect() {
  if (state.ended) { return; }
  window.clearTimeout(state.retryTimer);
  var url = wsURL();
  var ws;
  try {
    ws = new WebSocket(url);
  } catch (e) {
    reportError('无法创建连接');
    scheduleReconnect();
    return;
  }
  ws.binaryType = 'arraybuffer';
  state.ws = ws;

  ws.onopen = function () {
    state.connected = true;
    state.retries = 0;
    state.lastPingAt = now();
    setStatus('已连接', 'ok');
    setSub('等待画面…');
    sendHello();
    window.clearInterval(timers.ping);
    timers.ping = window.setInterval(function () {
      if (!state.connected) { return; }
      state.lastPingAt = now();
      sendJSON({ type: 'ping', t: Math.round(Date.now() & 0x7FFFFFFF) });
    }, PING_EVERY_MS);
    startStallWatch();
  };

  ws.onmessage = function (ev) {
    if (typeof ev.data === 'string') {
      handleText(ev.data);
      return;
    }
    handleBinary(ev.data);
  };

  ws.onerror = function () {
    /* onclose always follows; the message would duplicate the toast. */
  };

  ws.onclose = function (ev) {
    state.connected = false;
    window.clearInterval(timers.ping);
    stopStallWatch();
    destroyDecoders();
    if (state.ended) {
      setStatus('已结束', 'wait');
      return;
    }
    if (ev && ev.code === 4000) {
      overlayUI.show('!', '设备端已停止', 'iPhone 上的广播已经结束。', '重新连接', function () { location.reload(); });
      setStatus('已停止', 'bad');
      return;
    }
    scheduleReconnect();
  };
}

function scheduleReconnect() {
  state.ended = false;
  state.retries += 1;
  var delay = Math.min(8000, 400 * Math.pow(1.7, Math.min(state.retries, 6)));
  var jitter = Math.round(Math.random() * 120);
  setStatus('重连中…', 'wait');
  setSub('第 ' + state.retries + ' 次重连，' + ((delay + jitter) / 1000).toFixed(1) + ' 秒后重试');
  state.retryTimer = window.setTimeout(connect, delay + jitter);
}

function handleText(text) {
  var m;
  try {
    m = JSON.parse(text);
  } catch (e) {
    return;
  }
  if (!m || typeof m.type !== 'string') { return; }
  switch (m.type) {
    case 'ready': onReady(m); break;
    case 'config': onConfig(m); break;
    case 'format': onFormat(m); break;
    case 'status': onStatus(m); break;
    case 'ping': sendJSON({ type: 'pong', t: m.t || 0 }); break;
    case 'pong': onPong(m); break;
    case 'stats': onServerStats(m); break;
    case 'end':
      state.ended = true;
      onEnd(m.reason || '');
      break;
    case 'bye':
      state.ended = true;
      onEnd(m.reason || '');
      break;
    case 'error':
      reportError(m.text || m.message || '服务端报告错误');
      break;
    default:
      break;
  }
}

function onReady(m) {
  state.serverStats = null;
  setSub((m.name || '未知设备') + ' · ' + (m.fps ? m.fps + ' fps' : '等待画面'));
  if (m.maxFrameBytes) { /* server hint; local MAX_FRAME stays authoritative */ }
  if (m.audio === false) {
    els.btnMute.hidden = true;
    els.soundChip.hidden = true;
  }
  if (state.config) {
    applyConfig(state.config, 'ready');
  }
}

function onConfig(m) {
  var sps = m.sps ? decodeB64(m.sps) : null;
  var pps = m.pps ? decodeB64(m.pps) : null;
  var avcC = m.avcC ? decodeB64(m.avcC) : null;
  if (!avcC && sps && pps) { avcC = buildAvcC(sps, pps); }
  if (!avcC || avcC.length < 7) {
    reportError('config 缺少有效的 avcC');
    return;
  }
  applyConfig({ avcC: avcC, sps: sps, pps: pps }, 'config');
}

function onFormat(m) {
  if (m.w && m.h) {
    setSub((m.w + '×' + m.h) + (m.fps ? ' · ' + m.fps + ' fps' : '') + (m.codec ? ' · ' + m.codec : ''));
  }
}

function onStatus(m) {
  var tone = m.level === 'warn' ? 'warn' : (m.level === 'error' ? 'bad' : 'ok');
  setStatus(m.text || '…', tone);
  if (m.level === 'error') { toast(m.text || '服务端错误', 'bad'); }
}

function onPong(m) {
  var t = typeof m.t === 'number' ? m.t : 0;
  if (t > 0) {
    var rtt = Date.now() - t;
    if (rtt >= 0 && rtt < 60000) { state.rtt = rtt; }
  }
  if (state.statsVisible) { updateStats(); }
}

function onServerStats(m) {
  state.serverStats = m;
  if (state.statsVisible) { updateStats(); }
}

function onEnd(reason) {
  window.clearInterval(timers.ping);
  stopStallWatch();
  destroyDecoders();
  setStatus('已结束', 'wait');
  setSub(reason || '广播已结束');
  overlayUI.show('■', '投屏已结束', reason || 'iPhone 已停止广播。', '重新连接', function () { location.reload(); });
}

/* ------------------------------------------------------------- binary frames */

function readU32(u, o) {
  return ((u[o] << 24) | (u[o + 1] << 16) | (u[o + 2] << 8) | u[o + 3]) >>> 0;
}

function handleBinary(buffer) {
  var u;
  try { u = new Uint8Array(buffer); } catch (e) { return; }
  if (u.length < HEADER_BYTES) { return; }
  if (u[0] !== MAGIC) { reportError('媒体帧 magic 错误: 0x' + u[0].toString(16)); return; }

  var kind = u[1];
  var flags = u[2];
  var seq = readU32(u, 3);
  var pts = readU32(u, 7);
  var len = readU32(u, 11);

  if (len > MAX_FRAME) { reportError('媒体帧过大: ' + len); return; }
  if (HEADER_BYTES + len !== u.length) {
    reportError('媒体帧长度不符: 头 ' + len + ' / 实际 ' + (u.length - HEADER_BYTES));
    return;
  }
  var payload = u.subarray(HEADER_BYTES);

  if (kind === KIND_VIDEO) {
    noteSeq(KIND_VIDEO, seq);
    state.lastVideoAt = now();
    onVideoFrame(flags, seq, pts, payload);
  } else if (kind === KIND_AUDIO) {
    noteSeq(KIND_AUDIO, seq);
    state.lastAudioAt = now();
    feedAudio(payload, pts);
  }
}

function noteSeq(kind, seq) {
  var key = kind === KIND_VIDEO ? 'lastSeqVideo' : 'lastSeqAudio';
  var last = state[key];
  if (last >= 0 && seq > last) {
    var gap = seq - last - 1;
    if (gap > 0 && gap < 10000) { state.dropped += gap; }
  }
  state[key] = seq;
}

function onVideoFrame(flags, seq, pts, payload) {
  if ((flags & FLAG_INLINE_CONFIG) !== 0) {
    if (payload.length < 4) { return; }
    var n = readU32(payload, 0);
    if (n <= 0 || 4 + n > payload.length) { return; }
    var inline = payload.subarray(4, 4 + n);
    if (inline[0] === 1 && inline.length >= 7) {
      var codec = codecFromAvcC(inline);
      if (codec && (!state.config || !sameBytes(state.config.avcC, inline))) {
        applyConfig({ avcC: inline, sps: null, pps: null }, 'inline');
      }
    }
    payload = payload.subarray(4 + n);
    if (!payload.length) { return; }
  }

  var key = (flags & FLAG_KEY) !== 0;
  if (!state.config) {
    if (key) { requestKeyframe(false); }
    return;
  }
  state.bytes += payload.length;
  state.windowFrames += 1;
  state.frames += 1;
  if (!state.firstFrameAt) { state.firstFrameAt = now(); }
  if (state.mode === 'webcodecs') { feedWebCodecs(payload, key, pts); }
  else if (state.mode === 'mse') { feedMSE(payload, key, pts); }
}

/* --------------------------------------------------------------- watchdogs */

function startStallWatch() {
  window.clearInterval(timers.stall);
  timers.stall = window.setInterval(function () {
    if (!state.connected) { return; }
    var t = now();
    if (t - state.lastVideoAt > STALL_MS) {
      overlayUI.show('◌', '等待画面', '已连接，正在等待 iPhone 发送画面。', null, null);
      setStatus('等待画面', 'wait');
      requestKeyframe(false);
    }
    if (t - state.lastPingAt > PING_EVERY_MS * 3) {
      state.lastPingAt = t;
      try { state.ws.close(4001, 'ping timeout'); } catch (e) { /* already gone */ }
    }
  }, 1000);
}

function stopStallWatch() {
  window.clearInterval(timers.stall);
  timers.stall = 0;
}