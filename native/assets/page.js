(() => {
  'use strict';

  const $ = (id) => document.getElementById(id);
  const params = new URLSearchParams(location.search);
  const embed = params.get('embed') === '1';
  const body = document.body;
  body.classList.toggle('embed', embed);

  // ---- addressing: /<token>/screen/<id> -> ws /<token>/ws/<id> ----
  const path = location.pathname;
  const cut = path.indexOf('/screen/');
  const base = path.slice(0, cut);
  const idPart = path.slice(cut + '/screen/'.length);
  let deviceId = idPart;
  try {
    deviceId = decodeURIComponent(idPart);
  } catch (_) {
    /* keep the raw id */
  }
  const wsUrl = (location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + base + '/ws/' + idPart;

  // ---- elements ----
  const canvas = $('screen');
  const ctx = canvas.getContext('2d', { alpha: false });
  const wrap = $('screenwrap');
  const device = $('device');
  const toolbar = $('toolbar');
  const overlay = $('overlay');
  const ovSpin = overlay.querySelector('.spin');
  const ovGlyph = overlay.querySelector('.glyph');
  const ovGlyphPath = $('glyph-path');
  const ovTitle = overlay.querySelector('.title');
  const ovSub = overlay.querySelector('.sub');
  const ovCode = overlay.querySelector('code');
  const ovButton = overlay.querySelector('button');
  const pill = $('pill');
  const pillDot = pill.querySelector('.dot');
  const pillName = pill.querySelector('.name');
  const pillFps = pill.querySelector('.fps');
  const toastEl = $('toast');

  // ---- state ----
  const st = {
    platform: deviceId.startsWith('ios:') ? 'ios' : 'android',
    name: '',
    w: 0,
    h: 0,
    state: 'connecting',
    error: '',
    net: 'connecting', // connecting | open | down
  };
  let ws = null;
  let attempt = 0;
  let reconnectTimer = 0;
  let pingTimer = 0;
  let lastPong = 0;
  let pingN = 0;
  let idle = false;
  let hiddenTimer = 0;
  let errorSticky = false;

  // ---- icons and toolbar ----
  const ICONS = {
    back: '<path d="M14.5 6 8.5 12l6 6"/>',
    home: '<path d="M3.8 11.2 12 4l8.2 7.2"/><path d="M6 9.6v9.6h4.4v-5h3.2v5H18V9.6"/>',
    recents: '<rect x="6" y="6" width="12" height="12" rx="2.6"/>',
    rotate: '<path d="M19.5 12.2a7.5 7.5 0 1 1-2.4-5.5"/><path d="M19.6 4.8v4h-4"/>',
    screenshot:
      '<path d="M4.5 8.6A1.6 1.6 0 0 1 6.1 7h1.7l1.3-1.9h5.8L16.2 7h1.7a1.6 1.6 0 0 1 1.6 1.6v8.8a1.6 1.6 0 0 1-1.6 1.6H6.1a1.6 1.6 0 0 1-1.6-1.6z"/><circle cx="12" cy="12.9" r="3.2"/>',
    volume_up:
      '<path d="M4.5 9.7v4.6h3.1l4.1 3.4V6.3L7.6 9.7z"/><path d="M15.2 9.2a4 4 0 0 1 0 5.6"/><path d="M17.6 7a7.3 7.3 0 0 1 0 10"/>',
    volume_down: '<path d="M4.5 9.7v4.6h3.1l4.1 3.4V6.3L7.6 9.7z"/><path d="M15.2 9.2a4 4 0 0 1 0 5.6"/>',
    shutdown: '<path d="M12 4.2v7.3"/><path d="M7.2 7.1a7.2 7.2 0 1 0 9.6 0"/>',
    lock: '<rect x="6" y="10.8" width="12" height="8.6" rx="2.2"/><path d="M8.8 10.8V8.6a3.2 3.2 0 0 1 6.4 0v2.2"/>',
  };
  const LABELS = {
    back: '返回',
    home: '主屏幕',
    recents: '最近任务',
    rotate: '旋转',
    screenshot: '截图',
    volume_up: '音量+',
    volume_down: '音量−',
    shutdown: '关机',
    lock: '锁屏',
  };
  const GROUPS = {
    android: [
      ['back', 'home', 'recents'],
      ['rotate', 'screenshot'],
      ['volume_up', 'volume_down', 'lock'],
      ['shutdown'],
    ],
    ios: [
      ['home', 'lock'],
      ['rotate', 'screenshot'],
      ['shutdown'],
    ],
  };
  const EMBED_GROUPS = {
    android: [['back', 'home', 'recents']],
    ios: [['home', 'lock', 'screenshot']],
  };
  const GLYPH_WARN =
    'M12 8v5m0 3.2v.05M10.3 4.6 3.5 16.4A2 2 0 0 0 5.2 19.4h13.6a2 2 0 0 0 1.7-3L13.7 4.6a2 2 0 0 0-3.4 0z';
  const GLYPH_OFF = 'M12 4.2v7.3M7.2 7.1a7.2 7.2 0 1 0 9.6 0';

  let builtFor = '';
  // Shutting down takes a second click within this window, so a stray click can't do it.
  const CONFIRM_MS = 3000;
  let armedUntil = 0;
  function press(name, b) {
    if (name !== 'shutdown') {
      send({ t: 'button', name });
      return;
    }
    const now = Date.now();
    if (now < armedUntil) {
      armedUntil = 0;
      b.classList.remove('armed');
      send({ t: 'button', name });
      return;
    }
    armedUntil = now + CONFIRM_MS;
    b.classList.add('armed');
    toast('ok', '再按一次关机');
    setTimeout(() => {
      if (Date.now() >= armedUntil) b.classList.remove('armed');
    }, CONFIRM_MS);
  }
  function buildToolbar() {
    if (builtFor === st.platform) return;
    builtFor = st.platform;
    toolbar.textContent = '';
    const groups = (embed ? EMBED_GROUPS : GROUPS)[st.platform] || [];
    groups.forEach((names, gi) => {
      if (gi > 0) {
        const sep = document.createElement('div');
        sep.className = 'sep';
        toolbar.appendChild(sep);
      }
      names.forEach((name) => {
        const b = document.createElement('button');
        b.type = 'button';
        b.className = 'btn';
        b.dataset.name = name;
        b.dataset.tip = LABELS[name];
        b.setAttribute('aria-label', LABELS[name]);
        b.innerHTML = '<svg viewBox="0 0 24 24" aria-hidden="true">' + ICONS[name] + '</svg>';
        // Keep keyboard focus on the screen when a button is clicked.
        b.addEventListener('mousedown', (e) => e.preventDefault());
        b.addEventListener('click', () => press(name, b));
        toolbar.appendChild(b);
      });
    });
    syncToolbar();
  }

  function syncToolbar() {
    const live = st.net === 'open' && st.state === 'live';
    toolbar.querySelectorAll('.btn').forEach((b) => {
      b.disabled = !live;
    });
  }

  // ---- layout ----
  let frameW = 0;
  let frameH = 0;
  let bmp = null;
  let cssW = 200;
  let cssH = 433;
  let dpr = window.devicePixelRatio || 1;

  function aspectSource() {
    if (bmp) return [bmp.width, bmp.height];
    if (st.w > 0 && st.h > 0) return [st.w, st.h];
    if (frameW > 0 && frameH > 0) return [frameW, frameH];
    return [1080, 2340];
  }

  function radiusFor(w, h) {
    const short = Math.min(w, h);
    if (st.platform === 'ios') return short * (short / Math.max(w, h) > 0.62 ? 0.045 : 0.13);
    return short * 0.035;
  }

  function layout() {
    dpr = window.devicePixelRatio || 1;
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const bottom = embed || vw < 480 || vh < 420;
    body.classList.toggle('bottom', bottom);
    buildToolbar();

    const pad = embed ? 8 : 24;
    const padTop = embed ? 30 : 46;
    const gap = embed ? 8 : 14;
    const bz = embed ? 0 : 10;
    const tbW = toolbar.offsetWidth || 52;
    const tbH = toolbar.offsetHeight || 52;
    const availW = vw - pad * 2 - (bottom ? 0 : tbW + gap) - bz * 2;
    const availH = vh - padTop - pad - (bottom ? tbH + gap : 0) - bz * 2;
    const [fw, fh] = aspectSource();
    // Never draw bigger than the device's own pixels; they would only get blurry.
    const s = Math.min(Math.max(availW, 60) / fw, Math.max(availH, 100) / fh, 1);
    const w = Math.max(60, Math.floor(fw * s));
    const h = Math.max(60, Math.floor(fh * s));
    const radius = Math.round(radiusFor(w, h));
    device.style.setProperty('--r', radius + 'px');
    // Keep the device centred in the area below the pill.
    $('layout').style.paddingTop = padTop - pad > 0 ? padTop - pad + 'px' : '0';
    if (w !== cssW || h !== cssH || canvas.width !== Math.round(w * dpr) || canvas.height !== Math.round(h * dpr)) {
      cssW = w;
      cssH = h;
      wrap.style.width = w + 'px';
      wrap.style.height = h + 'px';
      canvas.width = Math.round(w * dpr);
      canvas.height = Math.round(h * dpr);
      paint();
    }
  }

  // ---- drawing ----
  let paintQueued = false;
  function paint() {
    if (paintQueued) return;
    paintQueued = true;
    requestAnimationFrame(() => {
      paintQueued = false;
      if (!bmp) {
        ctx.fillStyle = '#000';
        ctx.fillRect(0, 0, canvas.width, canvas.height);
        return;
      }
      ctx.imageSmoothingEnabled = true;
      ctx.imageSmoothingQuality = 'high';
      ctx.drawImage(bmp, 0, 0, canvas.width, canvas.height);
    });
  }

  let pending = null;
  let decoding = false;
  let framesThisSecond = 0;
  async function pump() {
    decoding = true;
    while (pending) {
      const data = pending;
      pending = null;
      try {
        const next = await createImageBitmap(new Blob([data], { type: 'image/jpeg' }));
        const reshape = !bmp || bmp.width !== next.width || bmp.height !== next.height;
        if (bmp) bmp.close();
        bmp = next;
        framesThisSecond++;
        if (reshape) layout();
        paint();
      } catch (_) {
        /* a broken frame is simply skipped */
      }
    }
    decoding = false;
  }
  function onFrame(buf) {
    if (document.hidden) return;
    pending = buf;
    if (!decoding) pump();
  }

  // ---- overlay / pill ----
  function showOverlay(kind, title, sub, code, retry) {
    overlay.classList.remove('hide');
    ovSpin.hidden = kind !== 'connecting';
    ovGlyph.hidden = kind === 'connecting';
    if (kind === 'off') ovGlyphPath.setAttribute('d', GLYPH_OFF);
    if (kind === 'error') ovGlyphPath.setAttribute('d', GLYPH_WARN);
    ovTitle.textContent = title;
    ovSub.textContent = sub || '';
    ovSub.hidden = !sub;
    ovCode.textContent = code || '';
    ovCode.hidden = !code;
    ovButton.hidden = !retry;
    ovButton.disabled = false;
    ovButton.textContent = '重试';
  }

  function displayName() {
    if (st.name) return st.name;
    const i = deviceId.indexOf(':');
    return (i >= 0 ? deviceId.slice(i + 1) : deviceId).replace(/_/g, ' ');
  }

  const AXE_HINT = 'brew install cameroncooke/axe/axe';

  function render() {
    const name = displayName();
    document.title = name || 'Sims';
    pillName.textContent = name;

    let dot = 'connecting';
    if (st.net !== 'open') {
      if (attempt >= 3) {
        dot = 'error';
        showOverlay(
          'error',
          '无法连接到 Sims 服务',
          'Tern 可能已重启或桥接服务已退出。\n请关闭后重新打开此页面,或点击重试。',
          '',
          true,
        );
      } else if (!idle) {
        showOverlay('connecting', '正在连接 ' + name + '...', '', '', false);
      }
    } else if (st.state === 'live') {
      dot = 'live';
      errorSticky = false;
      overlay.classList.add('hide');
    } else if (st.state === 'off') {
      dot = 'off';
      errorSticky = false;
      showOverlay('off', '设备未运行', '启动设备后会自动连接。', '', false);
    } else if (st.state === 'error') {
      dot = 'error';
      errorSticky = true;
      if (st.error.startsWith('未安装 AXe')) {
        showOverlay(
          'error',
          '未安装 AXe',
          'iOS 模拟器的画面与触控依赖 AXe。在终端运行下面的命令安装,然后点击重试。',
          AXE_HINT,
          true,
        );
      } else {
        showOverlay('error', st.error || '连接设备失败', '', '', true);
      }
    } else if (errorSticky) {
      // The bridge is retrying after a failure: keep the message instead of flickering.
      dot = 'error';
      ovButton.disabled = true;
      ovButton.textContent = '正在重试…';
    } else {
      showOverlay('connecting', '正在连接 ' + name + '...', '', '', false);
    }
    pillDot.className = 'dot ' + dot;
    if (st.state !== 'live' || st.net !== 'open') pillFps.textContent = '';
    syncToolbar();
  }

  let toastTimer = 0;
  function toast(kind, text) {
    toastEl.textContent = text;
    toastEl.className = 'show' + (kind === 'error' ? ' error' : '');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => {
      toastEl.className = '';
    }, 3400);
  }

  setInterval(() => {
    if (st.net === 'open' && st.state === 'live' && !document.hidden) {
      pillFps.textContent = '· ' + framesThisSecond + ' fps';
    }
    framesThisSecond = 0;
  }, 1000);

  // ---- socket ----
  function send(obj) {
    if (ws && ws.readyState === 1) ws.send(JSON.stringify(obj));
  }

  function sendView() {
    const r = canvas.getBoundingClientRect();
    if (r.width >= 1 && r.height >= 1) send({ t: 'view', w: r.width, h: r.height, dpr: window.devicePixelRatio || 1 });
  }

  function applyMeta(m) {
    const platformChanged = m.platform && m.platform !== st.platform;
    if (m.platform) st.platform = m.platform;
    st.name = m.name || st.name;
    st.w = m.w || 0;
    st.h = m.h || 0;
    st.state = m.state;
    st.error = m.error || '';
    if (platformChanged) builtFor = '';
    layout();
    render();
  }

  function stopPing() {
    clearInterval(pingTimer);
    pingTimer = 0;
  }

  function connect() {
    clearTimeout(reconnectTimer);
    if (ws) {
      ws.onclose = null;
      ws.onmessage = null;
      try {
        ws.close();
      } catch (_) {
        /* already closed */
      }
    }
    st.net = 'connecting';
    render();
    const sock = new WebSocket(wsUrl);
    ws = sock;
    sock.binaryType = 'arraybuffer';
    sock.onopen = () => {
      attempt = 0;
      st.net = 'open';
      lastPong = Date.now();
      sendView();
      stopPing();
      pingTimer = setInterval(() => {
        if (Date.now() - lastPong > 15000) {
          sock.close();
          return;
        }
        send({ t: 'ping', n: ++pingN });
      }, 4000);
      render();
    };
    sock.onmessage = (ev) => {
      if (typeof ev.data !== 'string') {
        onFrame(ev.data);
        return;
      }
      let m;
      try {
        m = JSON.parse(ev.data);
      } catch (_) {
        return;
      }
      if (m.t === 'meta') applyMeta(m);
      else if (m.t === 'pong') lastPong = Date.now();
      else if (m.t === 'notice') toast(m.kind, m.text);
    };
    sock.onclose = () => {
      stopPing();
      if (ws !== sock) return;
      st.net = 'down';
      if (idle) return;
      attempt++;
      render();
      reconnectTimer = setTimeout(connect, Math.min(5000, 400 * 2 ** Math.min(attempt, 4)));
    };
    sock.onerror = () => {};
  }

  ovButton.addEventListener('click', () => {
    attempt = 0;
    ovButton.disabled = true;
    ovButton.textContent = '正在重试…';
    connect();
  });

  // A hidden page should not keep the device stream alive.
  document.addEventListener('visibilitychange', () => {
    clearTimeout(hiddenTimer);
    if (document.hidden) {
      hiddenTimer = setTimeout(() => {
        idle = true;
        if (ws) ws.close();
      }, 8000);
    } else if (idle || st.net !== 'open') {
      idle = false;
      attempt = 0;
      connect();
    }
  });

  // ---- pointer input ----
  let active = null;
  let lastMove = null;
  let moveQueued = false;

  function point(e, clamp) {
    const r = canvas.getBoundingClientRect();
    if (r.width < 1 || r.height < 1) return null;
    const x = (e.clientX - r.left) / r.width;
    const y = (e.clientY - r.top) / r.height;
    if (!clamp && (x < 0 || x > 1 || y < 0 || y > 1)) return null;
    return { x: Math.min(1, Math.max(0, x)), y: Math.min(1, Math.max(0, y)) };
  }

  const live = () => st.net === 'open' && st.state === 'live';

  canvas.addEventListener('pointerdown', (e) => {
    canvas.focus({ preventScroll: true });
    if (!live()) return;
    if (e.button === 2) {
      if (st.platform === 'android') send({ t: 'button', name: 'back' });
      e.preventDefault();
      return;
    }
    if (e.button !== 0 || active !== null) return;
    const p = point(e, false);
    if (!p) return;
    active = e.pointerId;
    canvas.setPointerCapture(e.pointerId);
    send({ t: 'touch', a: 'down', x: p.x, y: p.y });
    e.preventDefault();
  });

  function flushMove() {
    moveQueued = false;
    if (lastMove && active !== null) send({ t: 'touch', a: 'move', x: lastMove.x, y: lastMove.y });
    lastMove = null;
  }

  canvas.addEventListener('pointermove', (e) => {
    if (e.pointerId !== active) return;
    lastMove = point(e, true);
    if (!moveQueued) {
      moveQueued = true;
      requestAnimationFrame(flushMove);
    }
  });

  function endPointer(e, phase) {
    if (e.pointerId !== active) return;
    const p = point(e, true) || lastMove || { x: 0.5, y: 0.5 };
    active = null;
    lastMove = null;
    send({ t: 'touch', a: phase, x: p.x, y: p.y });
    try {
      canvas.releasePointerCapture(e.pointerId);
    } catch (_) {
      /* capture already gone */
    }
  }
  canvas.addEventListener('pointerup', (e) => endPointer(e, 'up'));
  canvas.addEventListener('pointercancel', (e) => endPointer(e, 'cancel'));
  canvas.addEventListener('lostpointercapture', (e) => endPointer(e, 'cancel'));
  canvas.addEventListener('contextmenu', (e) => e.preventDefault());
  window.addEventListener('blur', () => {
    if (active !== null) endPointer({ pointerId: active, clientX: 0, clientY: 0, fake: true }, 'cancel');
  });

  // ---- wheel ----
  const wheel = { dx: 0, dy: 0, x: 0.5, y: 0.5 };
  let wheelQueued = false;
  canvas.addEventListener(
    'wheel',
    (e) => {
      e.preventDefault();
      if (!live()) return;
      const p = point(e, true);
      if (!p) return;
      const r = canvas.getBoundingClientRect();
      const unit = e.deltaMode === 1 ? 16 : e.deltaMode === 2 ? r.height : 1;
      wheel.dx += e.deltaX * unit;
      wheel.dy += e.deltaY * unit;
      wheel.x = p.x;
      wheel.y = p.y;
      if (!wheelQueued) {
        wheelQueued = true;
        requestAnimationFrame(() => {
          wheelQueued = false;
          const { dx, dy, x, y } = wheel;
          wheel.dx = 0;
          wheel.dy = 0;
          if (dx || dy) send({ t: 'scroll', x, y, dx, dy });
        });
      }
    },
    { passive: false },
  );

  // ---- keyboard and paste ----
  const MODIFIERS = new Set(['Shift', 'Control', 'Alt', 'Meta', 'CapsLock', 'AltGraph', 'OS', 'Process']);
  // With Ctrl/Cmd held, only editing shortcuts go to the device; the rest (reload, close, ...) stay with the browser.
  const SHORTCUT_KEYS = new Set([
    'Backspace',
    'Delete',
    'Enter',
    'ArrowLeft',
    'ArrowRight',
    'ArrowUp',
    'ArrowDown',
    'Home',
    'End',
  ]);

  function onKey(e, a) {
    if (!live() || e.isComposing || MODIFIERS.has(e.key)) return;
    const chord = e.ctrlKey || e.metaKey;
    if (chord) {
      const k = e.key.toLowerCase();
      if (k === 'v') return; // pasted through the paste event
      if (!/^[acxzy]$/.test(k) && !SHORTCUT_KEYS.has(e.key)) return;
    }
    const mods = [];
    if (e.shiftKey) mods.push('shift');
    if (e.ctrlKey) mods.push('ctrl');
    if (e.altKey) mods.push('alt');
    if (e.metaKey) mods.push('meta');
    e.preventDefault();
    const printable = [...e.key].length === 1 && !chord && !e.altKey;
    send({ t: 'key', a, key: e.key, code: e.code, text: printable ? e.key : '', mods });
  }
  window.addEventListener('keydown', (e) => onKey(e, 'down'));
  window.addEventListener('keyup', (e) => onKey(e, 'up'));
  window.addEventListener('paste', (e) => {
    if (!live()) return;
    const text = e.clipboardData ? e.clipboardData.getData('text') : '';
    if (text) {
      e.preventDefault();
      send({ t: 'text', text });
    }
  });

  // ---- sizing ----
  let viewTimer = 0;
  const watcher = new ResizeObserver(() => {
    clearTimeout(viewTimer);
    viewTimer = setTimeout(sendView, 150);
  });
  watcher.observe(canvas);
  window.addEventListener('resize', layout);
  (function watchDpr() {
    const mq = window.matchMedia('(resolution: ' + (window.devicePixelRatio || 1) + 'dppx)');
    mq.addEventListener(
      'change',
      () => {
        layout();
        sendView();
        watchDpr();
      },
      { once: true },
    );
  })();

  layout();
  render();
  connect();
})();
