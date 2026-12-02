/* DashCast receiver — part 3/3: H.264 parameter sets, WebCodecs, MSE muxer, audio, boot. */

/* ------------------------------------------------------------ base64 / avcC */

function decodeB64(text) {
  try {
    var raw = window.atob(text);
    var out = new Uint8Array(raw.length);
    for (var i = 0; i < raw.length; i += 1) { out[i] = raw.charCodeAt(i); }
    return out;
  } catch (e) {
    return null;
  }
}

function sameBytes(a, b) {
  if (!a || !b || a.length !== b.length) { return false; }
  for (var i = 0; i < a.length; i += 1) { if (a[i] !== b[i]) { return false; } }
  return true;
}

function hex2(v) {
  var s = (v & 0xFF).toString(16).toUpperCase();
  return s.length < 2 ? '0' + s : s;
}

function codecFromAvcC(avcC) {
  if (!avcC || avcC.length < 4 || avcC[0] !== 1) { return ''; }
  return 'avc1.' + hex2(avcC[1]) + hex2(avcC[2]) + hex2(avcC[3]);
}

function buildAvcC(sps, pps) {
  if (!sps || sps.length < 4 || !pps || !pps.length) { return null; }
  var out = new Uint8Array(11 + sps.length + pps.length);
  var o = 0;
  out[o++] = 1;
  out[o++] = sps[1];
  out[o++] = sps[2];
  out[o++] = sps[3];
  out[o++] = 0xFF;
  out[o++] = 0xE1;
  out[o++] = (sps.length >> 8) & 0xFF;
  out[o++] = sps.length & 0xFF;
  for (var i = 0; i < sps.length; i += 1) { out[o++] = sps[i]; }
  out[o++] = 1;
  out[o++] = (pps.length >> 8) & 0xFF;
  out[o++] = pps.length & 0xFF;
  for (var j = 0; j < pps.length; j += 1) { out[o++] = pps[j]; }
  return out;
}

function applyConfig(config, source) {
  config.codecString = codecFromAvcC(config.avcC);
  if (!config.codecString) {
    showUnsupported('H.264 参数集不完整（缺少 avcC 或 SPS/PPS）。');
    return;
  }
  state.config = config;
  state.codecString = config.codecString;
  if (hasWebCodecs()) {
    state.mode = 'webcodecs';
    setupWebCodecs();
    setSub('WebCodecs · ' + config.codecString + (source === 'inline' ? ' · 内联参数集' : ''));
    return;
  }
  if (hasMSE() && window.MediaSource) {
    state.mode = 'mse';
    setupMSE();
    setSub('MSE · ' + config.codecString);
    return;
  }
  showUnsupported('需要 WebCodecs 或 MediaSource（H.264）能力。');
}

function hasWebCodecs() {
  return typeof window.VideoDecoder === 'function' && typeof window.EncodedVideoChunk === 'function';
}

function mediaSourceCtor() {
  return window.ManagedMediaSource || window.MediaSource || null;
}

function hasMSE() {
  var MS = mediaSourceCtor();
  return !!(MS && typeof MS.isTypeSupported === 'function');
}

/* ------------------------------------------------------------- WebCodecs */

var wc = { decoder: null, pendingFrame: null, drawing: false };

function setupWebCodecs() {
  teardownWebCodecs();
  if (!state.config) { return; }
  try {
    wc.decoder = new VideoDecoder({
      output: function (frame) {
        if (wc.pendingFrame) { try { wc.pendingFrame.close(); } catch (e) { /* noop */ } }
        wc.pendingFrame = frame;
        if (!wc.drawing) { wc.drawing = true; window.requestAnimationFrame(drawPendingFrame); }
      },
      error: function (e) {
        reportError('解码器错误: ' + (e && e.message ? e.message : e));
        window.setTimeout(function () {
          if (state.mode === 'webcodecs') { setupWebCodecs(); requestKeyframe(false); }
        }, 250);
      }
    });
    wc.decoder.configure({
      codec: state.config.codecString,
      description: copyBytes(state.config.avcC),
      optimizeForLatency: true
    });
    els.view.hidden = false;
    els.video.hidden = true;
  } catch (e) {
    reportError('WebCodecs 配置失败: ' + (e && e.message ? e.message : e));
    if (hasMSE() && window.MediaSource) { state.mode = 'mse'; setupMSE(); }
  }
}

function copyBytes(view) {
  var out = new Uint8Array(view.length);
  out.set(view);
  return out;
}

var paint = { ctx: null, canvas: null };

function drawPendingFrame() {
  wc.drawing = false;
  var frame = wc.pendingFrame;
  wc.pendingFrame = null;
  if (!frame) { return; }
  try {
    var canvas = els.view;
    if (paint.canvas !== canvas) {
      paint.canvas = canvas;
      paint.ctx = canvas.getContext('2d', { alpha: false, desynchronized: true });
    }
    if (canvas.width !== frame.displayWidth || canvas.height !== frame.displayHeight) {
      canvas.width = frame.displayWidth || 1280;
      canvas.height = frame.displayHeight || 720;
    }
    if (paint.ctx) { paint.ctx.drawImage(frame, 0, 0, canvas.width, canvas.height); }
    if (!els.overlay.hidden) { els.overlay.hidden = true; }
    if (els.statusText.textContent !== '投屏中') { setStatus('投屏中', 'ok'); }
  } catch (e) {
    /* frame belongs to a torn-down decoder: ignore */
  } finally {
    try { frame.close(); } catch (e2) { /* already closed */ }
  }
}

function feedWebCodecs(payload, key, pts) {
  if (!wc.decoder || wc.decoder.state !== 'configured') { return; }
  state.decodeQueue = wc.decoder.decodeQueueSize;
  if (wc.decoder.decodeQueueSize > MAX_DECODE_QUEUE) {
    state.dropped += 1;
    if (key) { requestKeyframe(false); }
    return;
  }
  try {
    wc.decoder.decode(new EncodedVideoChunk({
      type: key ? 'key' : 'delta',
      timestamp: pts * 1000,
      data: copyBytes(payload)
    }));
  } catch (e) {
    reportError('丢帧: ' + (e && e.message ? e.message : e));
  }
}

function teardownWebCodecs() {
  if (wc.pendingFrame) {
    try { wc.pendingFrame.close(); } catch (e) { /* noop */ }
    wc.pendingFrame = null;
  }
  if (wc.decoder) {
    try { wc.decoder.close(); } catch (e2) { /* noop */ }
    wc.decoder = null;
  }
}

/* ------------------------------------------------------------------ MSE */

var mse = { source: null, buffer: null, queue: [], segmentSeq: 1, booted: false, lastPts: 0, objectURL: '' };

function u8b(v) { return new Uint8Array([v & 0xFF]); }
function u16b(v) { return new Uint8Array([(v >> 8) & 0xFF, v & 0xFF]); }
function u32b(v) { return new Uint8Array([(v >>> 24) & 0xFF, (v >>> 16) & 0xFF, (v >>> 8) & 0xFF, v & 0xFF]); }
function u64b(v) {
  return new Uint8Array([
    0, 0, 0, 0,
    (v >>> 24) & 0xFF, (v >>> 16) & 0xFF, (v >>> 8) & 0xFF, v & 0xFF
  ]);
}
function zeros(n) { return new Uint8Array(n); }

function box(type, parts) {
  var size = 8;
  var i;
  for (i = 0; i < parts.length; i += 1) { size += parts[i].length; }
  var out = new Uint8Array(size);
  var o = 0;
  out[o++] = (size >>> 24) & 0xFF; out[o++] = (size >>> 16) & 0xFF;
  out[o++] = (size >>> 8) & 0xFF; out[o++] = size & 0xFF;
  for (i = 0; i < 4; i += 1) { out[o++] = type.charCodeAt(i); }
  for (i = 0; i < parts.length; i += 1) { out.set(parts[i], o); o += parts[i].length; }
  return out;
}

function concatBytes(list) {
  var total = 0;
  var i;
  for (i = 0; i < list.length; i += 1) { total += list[i].length; }
  var out = new Uint8Array(total);
  var o = 0;
  for (i = 0; i < list.length; i += 1) { out.set(list[i], o); o += list[i].length; }
  return out;
}

function buildInitSegment() {
  var matrix = concatBytes([u32b(0x00010000), u32b(0), u32b(0), u32b(0), u32b(0x00010000), u32b(0), u32b(0), u32b(0), u32b(0x40000000)]);
  var mvhd = box('mvhd', [u32b(0), u32b(0), u32b(0), u32b(1000), u32b(0), u32b(0x00010000), u16b(0x0100), u16b(0), zeros(8), matrix, zeros(24), u32b(2)]);
  var tkhd = box('tkhd', [u32b(7), u32b(0), u32b(0), u32b(1), u32b(0), u32b(0), zeros(8), u16b(0), u16b(0), u16b(0), u16b(0), matrix, u32b(1280 << 16), u32b(720 << 16)]);
  var mdhd = box('mdhd', [u32b(0), u32b(0), u32b(0), u32b(90000), u32b(0), u16b(0x55C4), u16b(0)]);
  var hdlr = box('hdlr', [u32b(0), u32b(0), new Uint8Array([118, 105, 100, 101]), zeros(12), zeros(1)]);
  var avc1 = box('avc1', [
    zeros(6), u16b(1),
    u16b(0), u16b(0), zeros(12),
    u16b(1280), u16b(720),
    u32b(0x00480000), u32b(0x00480000),
    u32b(0), u16b(1), zeros(32), u16b(0x0018), u16b(0xFFFF),
    box('avcC', [state.config.avcC])
  ]);
  var stbl = box('stbl', [
    box('stsd', [u32b(0), u32b(1), avc1]),
    box('stts', [u32b(0)]),
    box('stsc', [u32b(0)]),
    box('stsz', [u32b(0), u32b(0)]),
    box('stco', [u32b(0)])
  ]);
  var minf = box('minf', [
    box('vmhd', [u32b(0), u16b(0), u16b(0), u16b(0)]),
    box('dinf', [box('dref', [u32b(0), u32b(1), box('url ', [u32b(1)])])]),
    stbl
  ]);
  var mdia = box('mdia', [mdhd, hdlr, minf]);
  var trak = box('trak', [tkhd, mdia]);
  var mvex = box('mvex', [box('trex', [u32b(0), u32b(1), u32b(1), u32b(0), u32b(0), u32b(0)])]);
  var moov = box('moov', [mvhd, trak, mvex]);
  var ftyp = box('ftyp', [new Uint8Array([105, 115, 111, 109]), u32b(0x200), new Uint8Array([105, 115, 111, 109, 105, 115, 111, 53, 97, 118, 99, 49])]);
  return concatBytes([ftyp, moov]);
}

function buildFragment(payload, key, pts) {
  var duration = mse.lastPts ? Math.max(1, Math.round((pts - mse.lastPts) * 90)) : Math.round(90000 / 30);
  mse.lastPts = pts;
  var tfhd = box('tfhd', [u32b(0x020000), u32b(1)]);
  var tfdt = box('tfdt', [u32b(0x01000000), u64b(Math.round(pts * 90))]);
  var sampleFlags = key ? u32b(0x02000000) : u32b(0x01010000);
  function trunWithOffset(offset) {
    return box('trun', [
      u32b(0x000305), u32b(1), u32b(offset), sampleFlags,
      u32b(duration), u32b(payload.length)
    ]);
  }
  var probe = trunWithOffset(0);
  var moofSize = box('moof', [box('mfhd', [u32b(0), u32b(mse.segmentSeq)]), box('traf', [tfhd, tfdt, probe])]).length;
  var moof = box('moof', [
    box('mfhd', [u32b(0), u32b(mse.segmentSeq)]),
    box('traf', [tfhd, tfdt, trunWithOffset(moofSize + 8)])
  ]);
  mse.segmentSeq += 1;
  return concatBytes([moof, box('mdat', [payload])]);
}

function setupMSE() {
  teardownMSE();
  var MS = mediaSourceCtor();
  if (!MS || !state.config) { return; }
  var mime = 'video/mp4; codecs="' + state.config.codecString + '"';
  if (typeof MS.isTypeSupported === 'function' && !MS.isTypeSupported(mime)) {
    showUnsupported('浏览器不支持 ' + state.config.codecString);
    return;
  }
  var source;
  try { source = new MS(); } catch (e) { showUnsupported('无法创建 MediaSource'); return; }
  mse.source = source;
  mse.queue = [];
  mse.segmentSeq = 1;
  mse.lastPts = 0;
  mse.booted = false;
  els.video.hidden = false;
  els.view.hidden = true;
  els.video.muted = state.muted;
  mse.objectURL = URL.createObjectURL(source);
  els.video.src = mse.objectURL;

  source.addEventListener('sourceopen', function () {
    if (!mse.source || mse.buffer) { return; }
    try {
      mse.buffer = source.addSourceBuffer(mime);
      mse.buffer.mode = 'segments';
      mse.buffer.addEventListener('updateend', onBufferUpdated);
      mse.buffer.appendBuffer(buildInitSegment());
      mse.booted = true;
    } catch (e) {
      showUnsupported('MSE 初始化失败: ' + (e && e.message ? e.message : e));
    }
  });
  els.video.addEventListener('error', function () {
    if (state.mode !== 'mse') { return; }
    reportError('视频缓冲区错误');
    window.setTimeout(function () {
      if (state.mode === 'mse') { setupMSE(); requestKeyframe(false); }
    }, 400);
  });
}

function onBufferUpdated() {
  var v = els.video;
  if (!mse.buffer || !mse.source || mse.source.readyState !== 'open') { return; }
  if (mse.queue.length) {
    var next = mse.queue.shift();
    try {
      mse.buffer.appendBuffer(buildFragment(next.payload, next.key, next.pts));
    } catch (e) {
      reportError('写入失败');
    }
    return;
  }
  try {
    if (v.buffered.length) {
      var end = v.buffered.end(v.buffered.length - 1);
      if (end - v.currentTime > 1.5) { v.currentTime = end - 0.3; }
    }
    if (v.paused) {
      var p = v.play();
      if (p && p.catch) { p.catch(function () { /* needs a gesture */ }); }
    }
  } catch (e) { /* ignore */ }
  if (v.readyState >= 2) {
    if (!els.overlay.hidden) { els.overlay.hidden = true; }
    if (els.statusText.textContent !== '投屏中') { setStatus('投屏中', 'ok'); }
  }
}

function feedMSE(payload, key, pts) {
  if (!state.config) { return; }
  if (!mse.booted || !mse.buffer) {
    if (mse.queue.length < 6) { mse.queue.push({ payload: copyBytes(payload), key: key, pts: pts }); }
    return;
  }
  if (mse.buffer.updating || mse.queue.length) {
    if (mse.queue.length > 90) { mse.queue.shift(); state.dropped += 1; }
    mse.queue.push({ payload: copyBytes(payload), key: key, pts: pts });
    return;
  }
  if (mse.buffer.buffered.length) {
    var end = mse.buffer.buffered.end(mse.buffer.buffered.length - 1);
    if (end - els.video.currentTime > 4 && !key) { state.dropped += 1; return; }
  }
  try {
    mse.buffer.appendBuffer(buildFragment(payload, key, pts));
  } catch (e) {
    state.dropped += 1;
    requestKeyframe(false);
  }
}

function teardownMSE() {
  mse.queue = [];
  if (mse.buffer) {
    try { mse.buffer.removeEventListener('updateend', onBufferUpdated); } catch (e) { /* noop */ }
    mse.buffer = null;
  }
  if (mse.source) {
    try { if (mse.source.readyState === 'open') { mse.source.endOfStream(); } } catch (e2) { /* noop */ }
    mse.source = null;
  }
  if (mse.objectURL) {
    try { URL.revokeObjectURL(mse.objectURL); } catch (e3) { /* noop */ }
    mse.objectURL = '';
  }
  mse.booted = false;
}

function destroyDecoders() {
  teardownWebCodecs();
  teardownMSE();
  state.mode = '';
  state.decodeQueue = 0;
}

/* ---------------------------------------------------------------- audio */

function unlockAudio() {
  if (state.audio) {
    if (state.audio.state === 'suspended') { state.audio.resume(); }
    els.btnSound.hidden = true;
    els.soundChip.hidden = true;
    return;
  }
  var Ctor = window.AudioContext || window.webkitAudioContext;
  if (!Ctor) { toast('此浏览器不支持 Web Audio', 'bad'); return; }
  try {
    state.audio = new Ctor({ sampleRate: 48000, latencyHint: 'interactive' });
  } catch (e) {
    state.audio = new Ctor();
  }
  els.btnSound.hidden = true;
  els.soundChip.hidden = true;
  els.btnMute.hidden = false;
  els.btnMute.setAttribute('aria-pressed', state.muted ? 'true' : 'false');
  flushAudioPending();
}

function toggleMute() {
  state.muted = !state.muted;
  els.btnMute.setAttribute('aria-pressed', state.muted ? 'true' : 'false');
  els.btnMute.textContent = state.muted ? '已静音' : '静音';
  if (els.video) { els.video.muted = state.muted; }
  if (state.audio) { state.audio.mute = state.muted; }
  sendJSON({ type: 'audio', enabled: !state.muted });
  toast(state.muted ? '已静音' : '声音已开启');
  if (!state.muted) { unlockAudio(); }
}

function feedAudio(payload, pts) {
  if (state.muted || !state.audio) { return; }
  var samples = payload.length >> 1;
  if (!samples) { return; }
  if (state.audio.state !== 'running') {
    els.soundChip.hidden = false;
    return;
  }
  var buffer = state.audio.createBuffer(1, samples, 48000);
  var data = buffer.getChannelData(0);
  for (var i = 0; i < samples; i += 1) {
    var v = (payload[i * 2 + 1] << 8) | payload[i * 2];
    if (v > 32767) { v -= 65536; }
    data[i] = v / 32768;
  }
  try {
    var source = state.audio.createBufferSource();
    source.buffer = buffer;
    source.connect(state.audio.destination);
    source.start();
  } catch (e) { /* ignore */ }
}

function flushAudioPending() {
  state.audioPending = [];
}

/* ------------------------------------------------------------------ boot */

function boot() {
  window.__dashcastBooted = true;
  bindUI();
  startStatsTimer();
  if (!hasWebCodecs() && !hasMSE()) {
    showUnsupported('需要 WebCodecs 或 MediaSource（H.264）。');
    return;
  }
  setStatus('连接中', 'wait');
  setSub('正在连接 iPhone…');
  overlayUI.show('◌', '等待画面', '请确认 iPhone 正在 DashCast 广播中。', null, null);
  connect();
}

if (document.readyState === 'loading') {
  document.addEventListener('DOMContentLoaded', boot);
} else {
  boot();
}