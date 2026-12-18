// Parachute phone web app: shows the Mac's screen and sends touch, typing and
// voice (as text) back over one WebSocket. Served by the Parachute Mac app through
// `tailscale serve`, so it only loads on the user's own tailnet over HTTPS.
'use strict';

(() => {
  const TOKEN_KEY = 'parachute.deviceKey';
  const LONG_PRESS_MS = 500;
  const DRAG_THRESHOLD_PX = 8;
  const MAX_TEXT = 1000;

  // macOS virtual key codes (kVK_ANSI_*) for typing with a modifier held.
  const KEY_CODES = {
    a: 0, s: 1, d: 2, f: 3, h: 4, g: 5, z: 6, x: 7, c: 8, v: 9, b: 11, q: 12, w: 13, e: 14, r: 15,
    y: 16, t: 17, '1': 18, '2': 19, '3': 20, '4': 21, '6': 22, '5': 23, '=': 24, '9': 25, '7': 26,
    '-': 27, '8': 28, '0': 29, ']': 30, o: 31, u: 32, '[': 33, i: 34, p: 35, l: 37, j: 38, "'": 39,
    k: 40, ';': 41, '\\': 42, ',': 43, '/': 44, n: 45, m: 46, '.': 47, ' ': 49, '`': 50,
  };
  const MOD_BITS = { command: 1, option: 2, control: 4, shift: 8 };
  const KEY_RETURN = 36;
  const KEY_DELETE = 51;

  const $ = (id) => document.getElementById(id);
  const stage = $('stage');
  const viewport = $('viewport');
  const canvas = $('screen');
  const ctx = canvas.getContext('2d');
  const overlay = $('overlay');
  const overlayText = $('overlay-text');
  const retryButton = $('retry');
  const banner = $('banner');
  const latency = $('latency');
  const kbd = $('kbd');
  const keysRow = $('keys');

  const deviceName = (() => {
    const ua = navigator.userAgent;
    if (/iPhone/.test(ua)) return 'iPhone (web)';
    if (/iPad|Macintosh/.test(ua) && navigator.maxTouchPoints > 1) return 'iPad (web)';
    if (/Android/.test(ua)) return 'Android (web)';
    return 'Phone (web)';
  })();

  let ws = null;
  let pairSecret = null;
  let welcome = null;
  let stopReconnecting = false;
  let reconnectDelay = 1000;
  let reconnectTimer = null;
  let pingTimer = null;

  // ---- Pairing link ----------------------------------------------------------
  // The QR code opens /#pair=<secret>. The fragment never leaves the phone except
  // over our own WebSocket; drop it from the address bar right away.
  const hashMatch = location.hash.match(/^#pair=([A-Za-z0-9_-]{10,128})$/);
  if (hashMatch) {
    pairSecret = hashMatch[1];
    history.replaceState(null, '', location.pathname);
  }

  function showOverlay(text, canRetry = false) {
    overlayText.textContent = text;
    retryButton.hidden = !canRetry;
    overlay.hidden = false;
  }

  function hideOverlay() { overlay.hidden = true; }

  function showBanner(text) {
    banner.textContent = text || '';
    banner.hidden = !text;
  }

  // ---- Connection --------------------------------------------------------------
  function send(type, body) {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    ws.send(JSON.stringify(body === undefined ? { type } : { type, body }));
  }

  function connect() {
    clearTimeout(reconnectTimer);
    if (ws && (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING)) return;
    if (!pairSecret && !localStorage.getItem(TOKEN_KEY)) {
      showOverlay('This phone isn’t paired yet. On your Mac, open Parachute in the menu bar, choose “Add phone…”, and scan the code with your Camera.');
      return;
    }
    if (!('VideoDecoder' in window)) {
      showOverlay('This browser can’t show the Mac screen. Use Safari on iOS 16.4 or later, or a recent Chrome.');
      return;
    }
    showOverlay('Connecting to your Mac…');
    const scheme = location.protocol === 'https:' ? 'wss' : 'ws';
    const socket = new WebSocket(`${scheme}://${location.host}/ws`);
    socket.binaryType = 'arraybuffer';
    ws = socket;

    socket.onopen = () => {
      reconnectDelay = 1000;
      if (pairSecret) {
        send('webPair', { secret: pairSecret, deviceName });
        pairSecret = null;
      } else {
        send('webHello', { token: localStorage.getItem(TOKEN_KEY), deviceName });
      }
    };

    socket.onmessage = (event) => {
      if (typeof event.data === 'string') {
        let message;
        try { message = JSON.parse(event.data); } catch { return; }
        handleMessage(message);
      } else {
        handleVideo(event.data);
      }
    };

    socket.onclose = () => {
      if (ws !== socket) return;
      ws = null;
      clearInterval(pingTimer);
      resetDecoder();
      welcome = null;
      if (stopReconnecting) return;
      if (!overlay.hidden && retryButton.hidden === false) return;
      showOverlay('Lost the connection. Reconnecting…');
      reconnectTimer = setTimeout(connect, reconnectDelay);
      reconnectDelay = Math.min(reconnectDelay * 2, 10000);
    };
  }

  function handleMessage(message) {
    const body = message.body || {};
    switch (message.type) {
      case 'webPaired':
        localStorage.setItem(TOKEN_KEY, body.token);
        send('webHello', { token: body.token, deviceName });
        break;
      case 'webError':
        if (body.code === 'unpaired') localStorage.removeItem(TOKEN_KEY);
        stopReconnecting = body.code !== 'busy';
        showOverlay(body.reason || 'The Mac refused the connection.', true);
        break;
      case 'welcome':
        welcome = body;
        stopReconnecting = false;
        hideOverlay();
        updateState(body.state);
        fitToStage();
        clearInterval(pingTimer);
        pingTimer = setInterval(() => send('ping', { t: Date.now() }), 5000);
        break;
      case 'state':
        updateState(body);
        break;
      case 'pong':
        latency.textContent = `${Math.max(0, Date.now() - body.t)} ms`;
        break;
      case 'bye':
        stopReconnecting = true;
        showOverlay(body.reason || 'The Mac ended the session.', true);
        break;
      default:
        break;
    }
  }

  function updateState(state) {
    if (!state) return;
    if (state.locked) showBanner('The Mac is locked. Unlock it at the Mac to keep going.');
    else if (state.away) showBanner('Away mode is on: the Mac’s screen is covered.');
    else showBanner('');
  }

  retryButton.addEventListener('click', () => {
    stopReconnecting = false;
    connect();
  });

  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible' && !ws && !stopReconnecting) connect();
  });

  // ---- Video -------------------------------------------------------------------
  // Each binary message: u32 big-endian sequence number, then a VideoFrame:
  // u8 version, u8 flags (bit 0 keyframe), u64 pts (µs), u16 width, u16 height,
  // u8 parameter set count + (u16 length + bytes) each, u32 length + AVCC data.
  let decoder = null;
  let decoderCodec = null;
  let decoderDescription = null;
  let waitingForKeyframe = true;

  function resetDecoder() {
    if (decoder && decoder.state !== 'closed') decoder.close();
    decoder = null;
    decoderCodec = null;
    decoderDescription = null;
    waitingForKeyframe = true;
  }

  function parseFrame(buffer) {
    const view = new DataView(buffer);
    let o = 0;
    const seq = view.getUint32(o); o += 4;
    const version = view.getUint8(o); o += 1;
    if (version !== 1) throw new Error('Unsupported video version');
    const flags = view.getUint8(o); o += 1;
    const pts = view.getUint32(o) * 4294967296 + view.getUint32(o + 4); o += 8;
    const width = view.getUint16(o); o += 2;
    const height = view.getUint16(o); o += 2;
    const setCount = view.getUint8(o); o += 1;
    const sets = [];
    for (let i = 0; i < setCount; i++) {
      const len = view.getUint16(o); o += 2;
      sets.push(new Uint8Array(buffer, o, len)); o += len;
    }
    const dataLength = view.getUint32(o); o += 4;
    const data = new Uint8Array(buffer, o, dataLength);
    return { seq, key: (flags & 1) === 1, pts, width, height, sets, data };
  }

  // Builds an avcC box (ISO/IEC 14496-15) from the SPS and PPS.
  function makeAvcC(sps, pps) {
    const out = new Uint8Array(11 + sps.length + pps.length);
    out.set([1, sps[1], sps[2], sps[3], 0xff, 0xe1, sps.length >> 8, sps.length & 0xff], 0);
    out.set(sps, 8);
    let o = 8 + sps.length;
    out.set([1, pps.length >> 8, pps.length & 0xff], o);
    out.set(pps, o + 3);
    return out;
  }

  function hex(byte) { return byte.toString(16).padStart(2, '0'); }

  function sameBytes(a, b) {
    if (!a || !b || a.length !== b.length) return false;
    for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
    return true;
  }

  function ensureDecoder(frame) {
    const sps = frame.sets.find((s) => (s[0] & 0x1f) === 7);
    const pps = frame.sets.find((s) => (s[0] & 0x1f) === 8);
    if (!sps || !pps) return false;
    const description = makeAvcC(sps, pps);
    if (decoder && sameBytes(description, decoderDescription)) return true;
    if (decoder && decoder.state !== 'closed') decoder.close();
    decoderCodec = `avc1.${hex(sps[1])}${hex(sps[2])}${hex(sps[3])}`;
    decoderDescription = description;
    decoder = new VideoDecoder({
      output: (videoFrame) => {
        if (canvas.width !== videoFrame.displayWidth || canvas.height !== videoFrame.displayHeight) {
          canvas.width = videoFrame.displayWidth;
          canvas.height = videoFrame.displayHeight;
          fitToStage();
        }
        ctx.drawImage(videoFrame, 0, 0);
        videoFrame.close();
      },
      error: () => {
        resetDecoder();
        send('requestKeyframe');
      },
    });
    decoder.configure({ codec: decoderCodec, description, optimizeForLatency: true });
    return true;
  }

  function handleVideo(buffer) {
    let frame;
    try { frame = parseFrame(buffer); } catch { return; }
    // Ack on arrival: the Mac stops encoding while too many frames are unacked.
    send('frameAck', { seq: frame.seq });
    if (frame.key) {
      if (!ensureDecoder(frame)) return;
      waitingForKeyframe = false;
    }
    if (waitingForKeyframe || !decoder || decoder.state !== 'configured') return;
    // If decoding falls behind, drop frames until the next keyframe.
    if (decoder.decodeQueueSize > 3 && !frame.key) {
      waitingForKeyframe = true;
      send('requestKeyframe');
      return;
    }
    try {
      decoder.decode(new EncodedVideoChunk({ type: frame.key ? 'key' : 'delta', timestamp: frame.pts, data: frame.data }));
    } catch {
      resetDecoder();
      send('requestKeyframe');
    }
  }

  // ---- Fit and zoom ----------------------------------------------------------------
  // The canvas is drawn at the stream's pixel size and scaled with a CSS transform.
  const view = { scale: 1, minScale: 1, x: 0, y: 0 };

  function applyView() {
    viewport.style.transform = `translate(${view.x}px, ${view.y}px) scale(${view.scale})`;
  }

  function clampView() {
    const w = canvas.width * view.scale;
    const h = canvas.height * view.scale;
    const sw = stage.clientWidth;
    const sh = stage.clientHeight;
    view.x = w <= sw ? (sw - w) / 2 : Math.min(0, Math.max(sw - w, view.x));
    view.y = h <= sh ? (sh - h) / 2 : Math.min(0, Math.max(sh - h, view.y));
  }

  function fitToStage() {
    if (!canvas.width || !canvas.height) return;
    view.minScale = Math.min(stage.clientWidth / canvas.width, stage.clientHeight / canvas.height);
    view.scale = view.minScale;
    clampView();
    applyView();
  }

  function zoomAt(clientX, clientY, newScale) {
    const rect = stage.getBoundingClientRect();
    const sx = clientX - rect.left;
    const sy = clientY - rect.top;
    const scale = Math.max(view.minScale, Math.min(view.minScale * 6, newScale));
    view.x = sx - ((sx - view.x) * scale) / view.scale;
    view.y = sy - ((sy - view.y) * scale) / view.scale;
    view.scale = scale;
    clampView();
    applyView();
  }

  window.addEventListener('resize', fitToStage);
  $('btn-fit').addEventListener('click', fitToStage);

  // ---- Touch ---------------------------------------------------------------------
  // One finger: tap = click, hold = right click, drag = drag on the Mac (pans instead
  // when zoomed in). Two fingers: move = scroll, pinch = zoom this view.
  function toMac(clientX, clientY) {
    const rect = canvas.getBoundingClientRect();
    const x = (clientX - rect.left) / rect.width;
    const y = (clientY - rect.top) / rect.height;
    return { x: Math.max(0, Math.min(1, x)), y: Math.max(0, Math.min(1, y)) };
  }

  function pointer(phase, clientX, clientY, button = 'left') {
    if (!welcome) return;
    const p = toMac(clientX, clientY);
    send('pointer', { x: p.x, y: p.y, phase, button });
  }

  let touch = null;

  function centroid(touches) {
    const a = touches[0];
    const b = touches[1];
    return { x: (a.clientX + b.clientX) / 2, y: (a.clientY + b.clientY) / 2, d: Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY) };
  }

  stage.addEventListener('touchstart', (e) => {
    e.preventDefault();
    kbd.blur();
    if (e.touches.length === 1) {
      const t = e.touches[0];
      touch = { mode: 'pending', startX: t.clientX, startY: t.clientY, lastX: t.clientX, lastY: t.clientY, timer: null };
      touch.timer = setTimeout(() => {
        if (touch && touch.mode === 'pending') {
          touch.mode = 'done';
          pointer('down', touch.startX, touch.startY, 'right');
          pointer('up', touch.startX, touch.startY, 'right');
          if (navigator.vibrate) navigator.vibrate(10);
        }
      }, LONG_PRESS_MS);
    } else if (e.touches.length === 2) {
      if (touch) {
        clearTimeout(touch.timer);
        if (touch.mode === 'drag') pointer('up', touch.lastX, touch.lastY);
      }
      const c = centroid(e.touches);
      touch = { mode: 'two', startD: c.d, lastX: c.x, lastY: c.y, lastD: c.d, pinch: false };
    }
  }, { passive: false });

  stage.addEventListener('touchmove', (e) => {
    e.preventDefault();
    if (!touch) return;
    if (touch.mode === 'two' && e.touches.length >= 2) {
      const c = centroid(e.touches);
      if (!touch.pinch && Math.abs(c.d - touch.startD) / Math.max(1, touch.startD) > 0.15) touch.pinch = true;
      if (touch.pinch) {
        zoomAt(c.x, c.y, (view.scale * c.d) / Math.max(1, touch.lastD));
      } else {
        // Natural scrolling: fingers up moves the content up.
        const dx = (touch.lastX - c.x) * 2;
        const dy = (touch.lastY - c.y) * 2;
        if (welcome && (dx || dy)) send('scroll', { dx: Math.max(-5000, Math.min(5000, dx)), dy: Math.max(-5000, Math.min(5000, dy)) });
      }
      touch.lastX = c.x;
      touch.lastY = c.y;
      touch.lastD = c.d;
      return;
    }
    if (e.touches.length !== 1) return;
    const t = e.touches[0];
    if (touch.mode === 'pending' && Math.hypot(t.clientX - touch.startX, t.clientY - touch.startY) > DRAG_THRESHOLD_PX) {
      clearTimeout(touch.timer);
      if (view.scale > view.minScale * 1.05) {
        touch.mode = 'pan';
      } else {
        touch.mode = 'drag';
        pointer('down', touch.startX, touch.startY);
      }
    }
    if (touch.mode === 'drag') {
      pointer('move', t.clientX, t.clientY);
    } else if (touch.mode === 'pan') {
      view.x += t.clientX - touch.lastX;
      view.y += t.clientY - touch.lastY;
      clampView();
      applyView();
    }
    touch.lastX = t.clientX;
    touch.lastY = t.clientY;
  }, { passive: false });

  function endTouch(e) {
    e.preventDefault();
    if (!touch || e.touches.length > 0) return;
    clearTimeout(touch.timer);
    if (touch.mode === 'pending') {
      pointer('down', touch.startX, touch.startY);
      pointer('up', touch.startX, touch.startY);
    } else if (touch.mode === 'drag') {
      pointer('up', touch.lastX, touch.lastY);
    }
    touch = null;
  }

  stage.addEventListener('touchend', endTouch, { passive: false });
  stage.addEventListener('touchcancel', endTouch, { passive: false });

  // Mouse support, for trying the page on a computer.
  let mouseDown = false;
  stage.addEventListener('mousedown', (e) => { mouseDown = true; pointer('down', e.clientX, e.clientY, e.button === 2 ? 'right' : 'left'); });
  stage.addEventListener('mousemove', (e) => { if (mouseDown) pointer('move', e.clientX, e.clientY); });
  window.addEventListener('mouseup', (e) => { if (mouseDown) { mouseDown = false; pointer('up', e.clientX, e.clientY, e.button === 2 ? 'right' : 'left'); } });
  stage.addEventListener('contextmenu', (e) => e.preventDefault());
  stage.addEventListener('wheel', (e) => { e.preventDefault(); if (welcome) send('scroll', { dx: e.deltaX, dy: e.deltaY }); }, { passive: false });

  // ---- Keyboard --------------------------------------------------------------------
  const modifiers = new Set();

  function modifierBits() {
    let bits = 0;
    for (const m of modifiers) bits |= MOD_BITS[m];
    return bits;
  }

  function clearModifiers() {
    modifiers.clear();
    keysRow.querySelectorAll('[data-mod]').forEach((b) => b.setAttribute('aria-pressed', 'false'));
  }

  function pressKey(code) {
    const mods = modifierBits();
    send('key', { code, modifiers: mods, down: true });
    send('key', { code, modifiers: mods, down: false });
    clearModifiers();
  }

  function sendText(text) {
    if (!text || !welcome) return;
    // With a modifier held, letters become key presses (⌘C, ⌘V, ⌘Space…).
    if (modifiers.size > 0) {
      for (const ch of text.toLowerCase()) {
        if (KEY_CODES[ch] !== undefined) pressKey(KEY_CODES[ch]);
      }
      return;
    }
    for (let i = 0; i < text.length; i += MAX_TEXT) {
      send('text', { string: text.slice(i, i + MAX_TEXT) });
    }
  }

  // The hidden textarea keeps a one-character sentinel so Backspace always has
  // something to delete and fires an input event.
  const SENTINEL = '\u200b';
  let composing = false;

  function resetKbd() {
    kbd.value = SENTINEL;
    kbd.setSelectionRange(1, 1);
  }

  function flushKbd() {
    const value = kbd.value;
    if (value.length === 0) {
      pressKey(KEY_DELETE);
    } else {
      const typed = value.startsWith(SENTINEL) ? value.slice(1) : value.replace(SENTINEL, '');
      const parts = typed.split('\n');
      parts.forEach((part, index) => {
        if (part) sendText(part);
        if (index < parts.length - 1) pressKey(KEY_RETURN);
      });
    }
    resetKbd();
  }

  kbd.addEventListener('compositionstart', () => { composing = true; });
  kbd.addEventListener('compositionend', () => { composing = false; flushKbd(); });
  kbd.addEventListener('input', (e) => { if (!composing && !e.isComposing) flushKbd(); });
  kbd.addEventListener('keydown', (e) => {
    if (e.key === 'Enter') { e.preventDefault(); pressKey(KEY_RETURN); }
  });

  $('btn-keyboard').addEventListener('click', () => {
    resetKbd();
    kbd.focus();
  });

  $('btn-keys').addEventListener('click', (e) => {
    keysRow.hidden = !keysRow.hidden;
    e.currentTarget.setAttribute('aria-pressed', String(!keysRow.hidden));
  });

  keysRow.addEventListener('click', (e) => {
    const button = e.target.closest('button');
    if (!button) return;
    if (button.dataset.mod) {
      const mod = button.dataset.mod;
      if (modifiers.has(mod)) modifiers.delete(mod); else modifiers.add(mod);
      button.setAttribute('aria-pressed', String(modifiers.has(mod)));
    } else if (button.dataset.key) {
      pressKey(Number(button.dataset.key));
    }
  });

  // ---- Voice -------------------------------------------------------------------------
  // Safari's speech recognition turns speech into text on the phone; the text is then
  // typed on the Mac (e.g. into an AI agent's prompt box). Without it, the keyboard's
  // own dictation button does the same job.
  const Recognition = window.SpeechRecognition || window.webkitSpeechRecognition;
  const voicePanel = $('voice-panel');
  const voiceText = $('voice-text');
  const voiceEnter = $('voice-enter');
  let recognition = null;
  let transcript = '';

  voiceEnter.checked = localStorage.getItem('parachute.voiceEnter') === '1';
  voiceEnter.addEventListener('change', () => localStorage.setItem('parachute.voiceEnter', voiceEnter.checked ? '1' : '0'));

  function stopVoice() {
    if (recognition) recognition.abort();
    recognition = null;
    voicePanel.hidden = true;
  }

  $('btn-voice').addEventListener('click', () => {
    if (!Recognition) {
      resetKbd();
      kbd.focus();
      showBanner('Use the microphone key on your keyboard to dictate.');
      setTimeout(() => showBanner(''), 4000);
      return;
    }
    if (recognition) { stopVoice(); return; }
    transcript = '';
    voiceText.textContent = 'Listening…';
    voicePanel.hidden = false;
    recognition = new Recognition();
    recognition.lang = navigator.language || 'en-US';
    recognition.interimResults = true;
    recognition.continuous = true;
    recognition.onresult = (event) => {
      let finalText = '';
      let interim = '';
      for (let i = 0; i < event.results.length; i++) {
        const r = event.results[i];
        if (r.isFinal) finalText += r[0].transcript; else interim += r[0].transcript;
      }
      transcript = finalText + interim;
      voiceText.textContent = transcript || 'Listening…';
    };
    recognition.onerror = (event) => {
      voiceText.textContent = event.error === 'not-allowed'
        ? 'Microphone access is off for this site. Allow it in Settings › Safari, then try again.'
        : 'Didn’t catch that. Try again.';
    };
    recognition.onend = () => { recognition = null; };
    recognition.start();
  });

  $('voice-cancel').addEventListener('click', stopVoice);
  $('voice-send').addEventListener('click', () => {
    const text = transcript.trim();
    stopVoice();
    if (text) {
      sendText(text);
      if (voiceEnter.checked) pressKey(KEY_RETURN);
    }
  });

  // ---- Go -------------------------------------------------------------------------------
  connect();
})();
