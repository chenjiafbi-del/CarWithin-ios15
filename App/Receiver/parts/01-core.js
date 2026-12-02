/* DashCast receiver — part 1/3: DOM, state, UI plumbing, formatting helpers.
 * This file is a fragment: Tools/build-receiver.js wraps parts 01..03 in one
 * IIFE and writes ../app.js, so every function below is in a single scope.
 *
 * Wire format (see PROTOCOL.md section 4), 15-byte header, big endian:
 *   0      magic 0xD1
 *   1      kind (1 = video, 2 = audio)
 *   2      flags (bit0 keyframe, bit1 inline avcC)
 *   3..6   seq
 *   7..10  pts (ms, since broadcast start)
 *   11..14 payload length
 */
'use strict';

var HEADER_BYTES = 15;
var MAGIC = 0xD1;
var KIND_VIDEO = 1;
var KIND_AUDIO = 2;
var FLAG_KEY = 1;
var FLAG_INLINE_CONFIG = 2;
var MAX_FRAME = 8 * 1024 * 1024;
var PING_EVERY_MS = 5000;
var STALL_MS = 2000;
var KEY_REQUEST_MIN_MS = 1000;
var MAX_DECODE_QUEUE = 12;

function $(id) { return document.getElementById(id); }

var els = {
  app: $('app'),
  view: $('view'),
  video: $('video'),
  topbar: $('topbar'),
  subStatus: $('subStatus'),
  status: $('status'),
  statusText: $('statusText'),
  btnKey: $('btnKey'),
  btnMute: $('btnMute'),
  btnQuality: $('btnQuality'),
  qualityMenu: $('qualityMenu'),
  btnStats: $('btnStats'),
  stats: $('stats'),
  statsPath: $('statsPath'),
  stFps: $('stFps'),
  stKbps: $('stKbps'),
  stDropped: $('stDropped'),
  stQueue: $('stQueue'),
  stRtt: $('stRtt'),
  stRetry: $('stRetry'),
  stServer: $('stServer'),
  btnFull: $('btnFull'),
  overlay: $('overlay'),
  overlayIcon: $('overlayIcon'),
  overlayTitle: $('overlayTitle'),
  overlayText: $('overlayText'),
  overlayAction: $('overlayAction'),
  btnSound: $('btnSound'),
  soundChip: $('soundChip'),
  toast: $('toast'),
  unsupported: $('unsupported'),
  unsupportedText: $('unsupportedText')
};

var state = {
  ws: null,
  connected: false,
  ended: false,
  retries: 0,
  retryTimer: 0,
  codecString: '',
  config: null,                // { avcC: Uint8Array, sps: Uint8Array|null, pps: Uint8Array|null }
  mode: '',                    // 'webcodecs' | 'mse' | ''
  quality: { kbps: 0, fps: 0 },
  muted: false,
  immersive: false,
  statsVisible: false,
  bytes: 0,
  dropped: 0,
  kbps: 0,
  decodeQueue: 0,
  lastSeqVideo: -1,
  lastSeqAudio: -1,
  lastVideoAt: 0,
  lastAudioAt: 0,
  firstFrameAt: 0,
  frames: 0,
  fps: 0,
  windowStart: 0,
  windowFrames: 0,
  rtt: -1,
  serverStats: null,
  lastKeyRequestAt: 0,
  lastPingAt: 0,
  audio: null,
  audioBlocked: false,
  audioPending: []
};

var timers = { stats: 0, stall: 0, ping: 0, toast: 0 };

function now() { return (window.performance && performance.now) ? performance.now() : Date.now(); }

function formatKbps(bytes, ms) {
  if (!ms || ms <= 0) { return 0; }
  return (bytes * 8) / ms;
}

function toast(text, tone) {
  if (!text) { return; }
  els.toast.textContent = text;
  els.toast.className = 'toast' + (tone ? ' tone-' + tone : '');
  els.toast.hidden = false;
  window.clearTimeout(timers.toast);
  timers.toast = window.setTimeout(function () { els.toast.hidden = true; }, 2600);
}

function setStatus(text, tone) {
  els.statusText.textContent = text;
  els.status.className = 'status' + (tone ? ' tone-' + tone : ' tone-wait');
}

function setSub(text) { els.subStatus.textContent = text; }

var overlayUI = {
  show: function (icon, title, text, actionLabel, onAction) {
    els.overlayIcon.textContent = icon || '◌';
    els.overlayTitle.textContent = title || '';
    els.overlayText.textContent = text || '';
    if (actionLabel) {
      els.overlayAction.textContent = actionLabel;
      els.overlayAction.hidden = false;
      els.overlayAction.onclick = function () {
        els.overlayAction.hidden = true;
        if (onAction) { onAction(); }
      };
    } else {
      els.overlayAction.hidden = true;
      els.overlayAction.onclick = null;
    }
    els.overlay.hidden = false;
  },
  hide: function () { els.overlay.hidden = true; }
};

function showUnsupported(text) {
  if (text) { els.unsupportedText.textContent = text; }
  els.unsupported.hidden = false;
  els.overlay.hidden = true;
  setStatus('不支持', 'bad');
}

function reportError(text) {
  toast(text, 'bad');
  setStatus(text, 'bad');
}

function setQualityMenuOpen(open) {
  els.qualityMenu.hidden = !open;
  els.btnQuality.setAttribute('aria-expanded', open ? 'true' : 'false');
}

function syncQualityMenu() {
  var items = els.qualityMenu.querySelectorAll('.menu-item');
  for (var i = 0; i < items.length; i += 1) {
    var item = items[i];
    var kbps = Number(item.getAttribute('data-kbps')) || 0;
    var fps = Number(item.getAttribute('data-fps')) || 0;
    var on = kbps === state.quality.kbps && fps === state.quality.fps;
    item.setAttribute('aria-checked', on ? 'true' : 'false');
  }
  if (!state.quality.kbps) {
    els.btnQuality.textContent = '画质';
  } else {
    els.btnQuality.textContent = state.quality.kbps >= 1000
      ? (state.quality.kbps / 1000) + 'M'
      : state.quality.kbps + 'k';
  }
}

function toggleStats() {
  state.statsVisible = !state.statsVisible;
  els.stats.hidden = !state.statsVisible;
  els.btnStats.setAttribute('aria-pressed', state.statsVisible ? 'true' : 'false');
  if (state.statsVisible) { updateStats(); }
}

function updateStats() {
  els.stFps.textContent = state.fps ? state.fps.toFixed(1) : '—';
  els.stKbps.textContent = state.kbps ? Math.round(state.kbps) + ' kbps' : '—';
  els.stDropped.textContent = String(state.dropped);
  els.stQueue.textContent = String(state.decodeQueue);
  els.stRtt.textContent = state.rtt >= 0 ? Math.round(state.rtt) + ' ms' : '—';
  els.stRetry.textContent = String(state.retries);
  els.statsPath.textContent = state.mode === 'mse' ? 'MSE' : (state.mode === 'webcodecs' ? 'WebCodecs' : '—');
  var s = state.serverStats;
  els.stServer.textContent = '服务端：' + (s
    ? 'fps ' + (Number(s.fps) || 0).toFixed(1) + ' · ' + Math.round(Number(s.kbps) || 0) + ' kbps'
      + (Number(s.dropped) ? ' · 丢弃 ' + s.dropped : '')
    : '—');
}

function startStatsTimer() {
  window.clearInterval(timers.stats);
  state.windowStart = now();
  timers.stats = window.setInterval(function () {
    var dt = now() - state.windowStart;
    if (dt > 700) {
      state.fps = (state.windowFrames * 1000) / dt;
      state.kbps = formatKbps(state.bytes, dt);
      state.windowFrames = 0;
      state.bytes = 0;
      state.windowStart = now();
      if (state.statsVisible) { updateStats(); }
    }
  }, 500);
}

function setImmersive(on) {
  state.immersive = on;
  els.app.className = 'app' + (on ? ' is-immersive' : '');
  if (!on) { setQualityMenuOpen(false); }
}

function toggleFullscreen() {
  var doc = document;
  var el = doc.documentElement;
  var isFull = doc.fullscreenElement || doc.webkitFullscreenElement;
  try {
    if (!isFull) {
      var request = el.requestFullscreen || el.webkitRequestFullscreen;
      if (!request) { toast('此浏览器不支持全屏'); return; }
      var p = request.call(el);
      if (p && p.catch) { p.catch(function () { toast('浏览器拒绝了全屏请求'); }); }
    } else {
      var exit = doc.exitFullscreen || doc.webkitExitFullscreen;
      if (exit) { exit.call(doc); }
    }
  } catch (e) {
    toast('全屏不可用');
  }
}

function bindUI() {
  els.btnStats.addEventListener('click', toggleStats);
  els.btnFull.addEventListener('click', toggleFullscreen);
  els.btnKey.addEventListener('click', function () { requestKeyframe(true); });
  els.btnMute.addEventListener('click', toggleMute);
  els.btnQuality.addEventListener('click', function (e) {
    e.stopPropagation();
    setQualityMenuOpen(els.qualityMenu.hidden);
  });
  els.qualityMenu.addEventListener('click', function (e) {
    var item = e.target.closest ? e.target.closest('.menu-item') : null;
    if (!item) { return; }
    var kbps = Number(item.getAttribute('data-kbps')) || 0;
    var fps = Number(item.getAttribute('data-fps')) || 0;
    state.quality = { kbps: kbps, fps: fps };
    try { window.localStorage.setItem('dashcast.quality', kbps + ':' + fps); } catch (err) { /* private mode */ }
    syncQualityMenu();
    setQualityMenuOpen(false);
    sendJSON({ type: 'quality', maxKbps: kbps, maxFps: fps });
    toast(kbps
      ? '画质：' + (kbps >= 1000 ? (kbps / 1000) + ' Mbps' : kbps + ' kbps') + (fps ? ' · ' + fps + ' fps' : '')
      : '画质：自动');
  });
  document.addEventListener('click', function (e) {
    if (!els.qualityMenu.hidden && !els.qualityMenu.contains(e.target) && e.target !== els.btnQuality) {
      setQualityMenuOpen(false);
    }
    if (e.target === els.view || e.target === els.video) {
      setImmersive(!state.immersive);
    }
  });
  document.addEventListener('keydown', function (e) {
    if (e.key === 'Escape') { setImmersive(false); }
    else if (e.key === 'f' || e.key === 'F') { toggleFullscreen(); }
    else if (e.key === 's' || e.key === 'S') { toggleStats(); }
  });
  els.btnSound.addEventListener('click', unlockAudio);
  els.soundChip.addEventListener('click', unlockAudio);
  var restore = '';
  try { restore = window.localStorage.getItem('dashcast.quality') || ''; } catch (err) { restore = ''; }
  if (restore) {
    var parts = restore.split(':');
    state.quality = { kbps: Number(parts[0]) || 0, fps: Number(parts[1]) || 0 };
  }
  syncQualityMenu();
}
