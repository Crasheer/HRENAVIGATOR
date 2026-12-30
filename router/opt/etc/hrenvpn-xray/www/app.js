/* HRENAVIGATOR panel: frontend (no external dependencies, CSP-safe) */
(function () {
  'use strict';

  var $ = function (id) { return document.getElementById(id); };
  var API = '/cgi-bin/api.sh/';
  var S = {
    authed: false,
    status: null,
    servers: null,
    view: 'servers',
    logTab: 'xray',
    logsTimer: null,
    pollTimer: null,
    pingBusy: false,
    speedBusy: false,
    speedResults: {},
    autoBusy: false,
    autoTimer: null,
    autoFastUntil: 0,
    subAutoBusy: false,
    subAutoFastUntil: 0,
    autoApplyBusy: false,
    statusBusy: false,
    logReq: 0,
    appUpdate: null,
    appUpdateBase: '',
    appUpdateBusy: false,
    appUpdateAction: '',
    appUpdateFastUntil: 0,
    appUpdateReloading: false,
    updateTimer: null,
    xrayUpdate: null,
    xrayUpdateBusy: false,
    xrayUpdateAction: '',
    xrayUpdateFastUntil: 0,
    xrayUpdateTimer: null,
    traffic: { timer: null, busy: false, history: [], last: null, errors: 0 }
  };

  function esc(s) {
    return String(s === null || s === undefined ? '' : s)
      .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
      .replace(/"/g, '&quot;').replace(/'/g, '&#39;');
  }

  function toast(msg, type) {
    var box = $('toasts');
    var el = document.createElement('div');
    el.className = 'toast' + (type ? ' ' + type : '');
    el.textContent = msg;
    box.appendChild(el);
    setTimeout(function () { if (el.parentNode) el.parentNode.removeChild(el); }, type === 'err' ? 7000 : 4200);
  }

  function setBusy(btn, on) {
    if (!btn) return;
    btn.classList.toggle('is-busy', !!on);
    if (on) btn.setAttribute('disabled', 'disabled');
    else btn.removeAttribute('disabled');
  }

  function setGroupBusy(selector, on) {
    var list = document.querySelectorAll(selector);
    for (var i = 0; i < list.length; i++) setBusy(list[i], on);
  }

  async function api(path, opts) {
    opts = opts || {};
    var init = { method: opts.method || 'GET', credentials: 'same-origin', cache: 'no-store', headers: {} };
    if (init.method !== 'GET') {
      init.headers['X-HX'] = '1';
      init.headers['Content-Type'] = 'application/json';
      init.body = JSON.stringify(opts.body || {});
    }
    var res;
    try {
      res = await fetch(API + path, init);
    } catch (e) {
      var ne = new Error('Нет связи с панелью');
      ne.network = true;
      throw ne;
    }
    var data = null;
    try { data = await res.json(); } catch (e) { data = null; }
    if (res.status === 401) {
      if (S.authed) showLogin();
      var ae = new Error((data && data.error) || 'Требуется вход');
      ae.unauthorized = true;
      throw ae;
    }
    if (!res.ok) {
      var err = new Error((data && data.error) || ('Ошибка запроса (' + res.status + ')'));
      err.data = data || {};
      throw err;
    }
    return data || {};
  }

  /* ------------------------------------------------------------ views */

  function showLogin() {
    S.authed = false;
    S.speedBusy = false;
    S.speedResults = {};
    S.autoBusy = false;
    S.autoFastUntil = 0;
    S.subAutoBusy = false;
    S.subAutoFastUntil = 0;
    S.autoApplyBusy = false;
    S.appUpdate = null;
    S.appUpdateBase = '';
    S.appUpdateBusy = false;
    S.appUpdateAction = '';
    S.appUpdateFastUntil = 0;
    S.appUpdateReloading = false;
    stopTimers();
    S.traffic.history = [];
    S.traffic.last = null;
    S.traffic.errors = 0;
    $('app').classList.add('hidden');
    $('loginView').classList.remove('hidden');
    $('loginPass').value = '';
    $('loginError').classList.add('hidden');
    setTimeout(function () {
      try { ($('loginUser').value ? $('loginPass') : $('loginUser')).focus(); } catch (e) {}
    }, 50);
  }

  async function showApp() {
    S.authed = true;
    $('loginView').classList.add('hidden');
    $('app').classList.remove('hidden');
    switchView(S.view || 'servers');
    await Promise.all([loadStatus(), loadServers()]);
    startPolling();
    if (S.servers && S.servers.subscriptions && S.servers.subscriptions.length) {
      var needPing = false;
      S.servers.subscriptions.forEach(function (sub) {
        (sub.servers || []).forEach(function (srv) {
          if (!isAuto(srv) && (srv.ping === null || srv.ping === undefined)) needPing = true;
        });
      });
      if (needPing) pingAll(null);
    }
  }

  function stopTimers() {
    if (S.pollTimer) { clearInterval(S.pollTimer); S.pollTimer = null; }
    if (S.autoTimer) { clearInterval(S.autoTimer); S.autoTimer = null; }
    if (S.logsTimer) { clearInterval(S.logsTimer); S.logsTimer = null; }
    if (S.updateTimer) { clearInterval(S.updateTimer); S.updateTimer = null; }
    if (S.xrayUpdateTimer) { clearInterval(S.xrayUpdateTimer); S.xrayUpdateTimer = null; }
    stopTraffic();
  }

  function startPolling() {
    if (S.pollTimer) clearInterval(S.pollTimer);
    S.pollTimer = setInterval(function () {
      if (!S.authed || document.hidden) return;
      if (S.view === 'servers' && !S.autoTimer) loadServers();
      if (S.view === 'servers' || S.view === 'control') loadStatus(true);
      if (S.view === 'control') { loadAppUpdate(true); loadXrayUpdate(true); }
    }, 12000);
  }

  function syncAutoPoll() {
    if (!S.authed) return;
    var a = S.servers && S.servers.auto_select;
    var sa = S.servers && S.servers.sub_auto;
    var need = !!(a && a.running) || !!(sa && sa.running) || (S.autoFastUntil > Date.now()) || (S.subAutoFastUntil > Date.now());
    if (need && !S.autoTimer) {
      S.autoTimer = setInterval(function () {
        if (S.authed && !document.hidden && S.view === 'servers') loadServers();
      }, 3000);
    } else if (!need && S.autoTimer) {
      clearInterval(S.autoTimer);
      S.autoTimer = null;
    }
  }

  function switchView(name) {
    S.view = name;
    var views = document.querySelectorAll('.view');
    for (var i = 0; i < views.length; i++) views[i].classList.add('hidden');
    var v = $('view-' + name);
    if (v) v.classList.remove('hidden');
    var nav = document.querySelectorAll('#mainNav .nav-link');
    for (var j = 0; j < nav.length; j++) nav[j].classList.toggle('is-active', nav[j].getAttribute('data-view') === name);
    if (S.logsTimer) { clearInterval(S.logsTimer); S.logsTimer = null; }
    if (name === 'logs') {
      loadLogs();
      S.logsTimer = setInterval(function () { if (!document.hidden) loadLogs(true); }, 6000);
    }
    if (name === 'servers') { startTraffic(); syncAutoPoll(); }
    else stopTraffic();
    if (name === 'control') { loadAppUpdate(); loadXrayUpdate(); }
    if (name === 'subs') renderSubsManage();
    window.scrollTo({ top: 0, behavior: 'smooth' });
  }

  /* ------------------------------------------------------------ status */

  function fmtUptime(sec) {
    sec = Math.floor(sec || 0);
    var d = Math.floor(sec / 86400), h = Math.floor((sec % 86400) / 3600), m = Math.floor((sec % 3600) / 60);
    if (d > 0) return d + ' д ' + h + ' ч';
    if (h > 0) return h + ' ч ' + m + ' мин';
    return m + ' мин';
  }

  function fmtKb(kb) {
    kb = Number(kb) || 0;
    if (kb >= 1024 * 1024) return (kb / 1024 / 1024).toFixed(1) + ' ГБ';
    return Math.round(kb / 1024) + ' МБ';
  }

  function fmtTime(ts) {
    if (!ts) return '—';
    var d = new Date(ts * 1000);
    return d.toLocaleString('ru-RU', { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' });
  }

  function fmtBytes(b) {
    b = Number(b);
    if (!isFinite(b) || b < 0) b = 0;
    if (b >= 1024 * 1024 * 1024) return (b / 1024 / 1024 / 1024).toFixed(2) + ' ГБ';
    if (b >= 1024 * 1024) return (b / 1024 / 1024).toFixed(1) + ' МБ';
    if (b >= 1024) return Math.round(b / 1024) + ' КБ';
    return Math.round(b) + ' Б';
  }

  function fmtSpeed(bytesPerSec) {
    var b = Number(bytesPerSec);
    if (!isFinite(b) || b < 0) b = 0;
    var bits = b * 8;
    if (bits >= 1e9) return (bits / 1e9).toFixed(2) + ' Гбит/с';
    if (bits >= 1e6) return (bits / 1e6).toFixed(1) + ' Мбит/с';
    if (bits >= 1e3) return Math.round(bits / 1e3) + ' Кбит/с';
    return Math.round(bits) + ' бит/с';
  }

  function fmtMbps(mbps) {
    var v = Number(mbps);
    if (!isFinite(v) || v < 0) v = 0;
    if (v >= 100) return v.toFixed(1) + ' Мбит/с';
    return v.toFixed(2) + ' Мбит/с';
  }

  function isAuto(srv) {
    return !!(srv && (srv.kind === 'auto' || srv.type === 'auto'));
  }

  function targetCount(srv) {
    return (srv && srv.targets && srv.targets.length) ? srv.targets.length : 0;
  }

  function serverWhere(srv) {
    if (!srv) return '';
    if (isAuto(srv)) {
      var n = targetCount(srv);
      return 'Авто' + (n ? ' · узлов: ' + n : '');
    }
    return srv.host + ':' + srv.port;
  }

  async function loadStatus(silent) {
    if (S.statusBusy) return;
    S.statusBusy = true;
    try {
      var d = await api('status');
      S.status = d;
      renderStatus();
    } catch (e) {
      if (!silent && !e.unauthorized) toast(e.message, 'err');
    } finally {
      S.statusBusy = false;
    }
  }

  function uplinkOptionLabel(it) {
    if (!it) return '';
    var name = String(it.name || '');
    var ndms = String(it.ndms || '');
    var desc = String(it.description || '').replace(/\s+/g, ' ').trim();
    var parts = [];
    if (desc && desc.toLowerCase() !== ndms.toLowerCase() && desc !== name) parts.push(desc);
    if (ndms && ndms !== name) parts.push(ndms);
    var label = parts.length ? (parts.join(' · ') + ' (' + name + ')') : name;
    var extra = [];
    if (it.defaultgw) extra.push('по умолчанию');
    if (it.ipv4) extra.push(String(it.ipv4));
    if (it.state && it.state !== 'up') extra.push('не активен');
    if (extra.length) label += ' — ' + extra.join(', ');
    return label;
  }

  function renderUplinkSelect(d) {
    var us = $('uplinkSelect');
    if (!us) return;
    var current = String((d && d.uplink_iface) || '');
    var raw = (d && Object.prototype.toString.call(d.uplink_interfaces) === '[object Array]') ? d.uplink_interfaces : [];
    var list = [];
    var byName = {};
    for (var i = 0; i < raw.length; i++) {
      var it = raw[i] || {};
      var nm = String(it.name || '');
      if (!nm || /[^A-Za-z0-9._-]/.test(nm) || byName[nm]) continue;
      byName[nm] = it;
      list.push(it);
    }
    var dirty = us.getAttribute('data-dirty') === '1';
    var desired = dirty ? us.value : current;
    if (!desired) desired = '';
    var sig = current + '\n' + list.map(function (it) {
      return String(it.name || '') + '\t' + uplinkOptionLabel(it);
    }).join('\n');
    if (us.getAttribute('data-sig') !== sig) {
      while (us.firstChild) us.removeChild(us.firstChild);
      var auto = document.createElement('option');
      auto.value = '';
      auto.textContent = 'Авто (маршрут по умолчанию)';
      us.appendChild(auto);
      for (var j = 0; j < list.length; j++) {
        var opt = document.createElement('option');
        opt.value = String(list[j].name);
        opt.textContent = uplinkOptionLabel(list[j]);
        us.appendChild(opt);
      }
      if (desired && !byName[desired]) {
        var fb = document.createElement('option');
        fb.value = desired;
        fb.textContent = desired + ' (нет в списке интерфейсов роутера)';
        us.appendChild(fb);
      }
      us.setAttribute('data-sig', sig);
    }
    us.value = desired;
    var uh = $('uplinkHint');
    if (uh) {
      var hint;
      if (!current) {
        hint = 'Текущий uplink: авто (маршрут по умолчанию)';
      } else if (byName[current]) {
        hint = 'Текущий uplink: ' + uplinkOptionLabel(byName[current]);
      } else {
        hint = 'Текущий uplink: ' + current + ' (интерфейс не найден на роутере)';
      }
      hint += ' · интерфейсов на роутере: ' + list.length;
      if (dirty) {
        var picked = us.value || '';
        hint += ' · выбрано: ' + (picked ? (byName[picked] ? uplinkOptionLabel(byName[picked]) : picked) : 'авто') + ' (не сохранено)';
      }
      uh.textContent = hint;
    }
  }

  function renderStatus() {
    var d = S.status;
    if (!d) return;
    var running = !!(d.xray && d.xray.running);
    var portOk = !!(d.xray && d.xray.port_1181);
    var active = d.active_server;
    var heroDot = $('heroDot'), heroState = $('heroState'), heroSub = $('heroSub');
    var top = $('topState'), topText = $('topStateText');

    if (running && portOk) {
      heroDot.className = 'status-dot status-dot-on';
      heroState.textContent = 'Xray работает';
      top.className = 'pill pill-on';
      topText.textContent = 'Xray работает';
    } else if (running) {
      heroDot.className = 'status-dot status-dot-on';
      heroState.textContent = 'Xray запущен, порт 1181 не слушается';
      top.className = 'pill pill-on';
      topText.textContent = 'Xray запущен';
    } else {
      heroDot.className = 'status-dot status-dot-off';
      heroState.textContent = 'Xray остановлен';
      top.className = 'pill pill-off';
      topText.textContent = 'Остановлен';
    }

    var activeStale = !!(d.active_stale && active);
    var activeAuto = isAuto(active);
    heroSub.textContent = active
      ? 'Активный сервер: ' + active.name + ' · ' + (activeAuto ? serverWhere(active) : (active.host + ':' + active.port + ' · ' + active.security + '/' + String(active.type).toUpperCase()))
        + (activeStale ? ' · ⚠ параметры сервера в подписке изменились — примените его заново' : '')
      : 'Активный сервер не выбран. Добавьте подписку и нажмите «Применить» у нужного сервера.';
    heroSub.classList.toggle('is-warn', activeStale);

    $('statActive').textContent = active ? active.name : '—';
    $('statActiveSub').textContent = active ? serverWhere(active) : 'не выбран';
    $('statRam').textContent = fmtKb(d.system.mem_available_kb);
    $('statRamSub').textContent = 'из ' + fmtKb(d.system.mem_total_kb);
    $('statDisk').textContent = fmtKb(d.system.opt_free_kb);
    $('statPort').textContent = portOk ? '1181 открыт' : '1181 закрыт';
    $('statUptime').textContent = 'uptime ' + fmtUptime(d.system.uptime_s) + ' · LA ' + (d.system.load || '—');
    $('footerActive').textContent = active ? ('Активный сервер: ' + active.name) : 'Сервер не выбран';
    if ($('footerVersion')) $('footerVersion').textContent = d.version ? (' v' + d.version) : '';

    $('controlXkeenState').textContent = 'Состояние: ' + (running ? ('Xray запущен' + (d.xray.pid ? ', PID ' + d.xray.pid : '') + (portOk ? ', порт 1181 слушается' : ', порт 1181 закрыт')) : 'Xray остановлен');

    renderUplinkSelect(d);

    var probeBtns = [$('probeActiveBtn'), $('probeActiveBtn2')];
    for (var i = 0; i < probeBtns.length; i++) {
      if (!probeBtns[i]) continue;
      probeBtns[i].disabled = !active;
      probeBtns[i].title = active ? '' : 'Сначала примените сервер';
    }
  }

  /* ------------------------------------------------------------ traffic */

  function niceMax(v) {
    v = Math.max(Number(v) || 0, 125000); // at least 1 Mbit/s
    var pow = Math.pow(10, Math.floor(Math.log(v) / Math.LN10));
    var f = v / pow;
    var n = f <= 1 ? 1 : f <= 2 ? 2 : f <= 5 ? 5 : 10;
    return n * pow;
  }

  function startTraffic() {
    stopTraffic();
    if (!S.authed) return;
    var empty = $('trafficEmpty');
    if (empty && !S.traffic.history.length) {
      empty.textContent = 'Ожидание данных…';
      empty.classList.remove('hidden');
    }
    loadTraffic();
    S.traffic.timer = setInterval(function () {
      if (!S.authed || document.hidden || S.view !== 'servers') return;
      loadTraffic();
    }, 1000);
  }

  function stopTraffic() {
    if (S.traffic.timer) { clearInterval(S.traffic.timer); S.traffic.timer = null; }
  }

  // Build graph points from the server 3-minute history (ages relative to the
  // response time) so the chart is already filled when the page opens. When
  // the server history is unavailable or stale, keep the live point moving.
  function trafficPointsFrom(d, now) {
    var win = 185000;
    var pts = [];
    var raw = (d && Object.prototype.toString.call(d.history) === '[object Array]') ? d.history : [];
    for (var i = 0; i < raw.length; i++) {
      var h = raw[i];
      if (!h || typeof h !== 'object') continue;
      if (typeof h.age !== 'number' || typeof h.rx_bps !== 'number' || typeof h.tx_bps !== 'number') continue;
      var age = h.age;
      var rxv = h.rx_bps;
      var txv = h.tx_bps;
      if (!isFinite(age) || age < 0 || age > 185 || !isFinite(rxv) || !isFinite(txv)) continue;
      pts.push({ t: now - age * 1000, rx: Math.max(0, rxv), tx: Math.max(0, txv) });
    }
    pts.sort(function (a, b) { return a.t - b.t; });
    var liveRx = Math.max(0, Number(d && d.rx_bps) || 0);
    var liveTx = Math.max(0, Number(d && d.tx_bps) || 0);
    if (!pts.length || now - pts[pts.length - 1].t > 4500) {
      pts.push({ t: now, rx: liveRx, tx: liveTx });
    }
    var out = [];
    for (var j = 0; j < pts.length; j++) {
      if (pts[j].t < now - win) continue;
      if (out.length && Math.abs(out[out.length - 1].t - pts[j].t) < 1) {
        out[out.length - 1] = pts[j];
      } else {
        out.push(pts[j]);
      }
    }
    if (out.length > 200) out.splice(0, out.length - 200);
    return out;
  }

  async function loadTraffic() {
    if (S.traffic.busy || !S.authed || document.hidden || S.view !== 'servers') return;
    S.traffic.busy = true;
    try {
      var d = await api('traffic');
      S.traffic.errors = 0;
      if (!d.available) {
        S.traffic.last = null;
        renderTrafficEmpty(d.error || 'Нет данных по интерфейсу');
        return;
      }
      var now = Date.now();
      S.traffic.last = d;
      S.traffic.history = trafficPointsFrom(d, now);
      renderTraffic();
      drawTraffic();
    } catch (e) {
      if (e.unauthorized) return;
      S.traffic.errors++;
      if (S.traffic.errors >= 3) renderTrafficEmpty('Нет связи с панелью');
    } finally {
      S.traffic.busy = false;
    }
  }

  function renderTraffic() {
    var d = S.traffic.last;
    if (!d) return;
    $('trafficRx').textContent = fmtSpeed(d.rx_bps);
    $('trafficTx').textContent = fmtSpeed(d.tx_bps);
    $('trafficTotals').textContent = 'принято ' + fmtBytes(d.rx_bytes) + ' · отправлено ' + fmtBytes(d.tx_bytes);
    $('trafficIface').textContent = d.label || d.iface || '—';
    var pill = $('trafficState'), txt = $('trafficStateText');
    if (pill && txt) {
      if (d.xray_running) {
        pill.className = 'pill pill-on';
        txt.textContent = 'онлайн';
      } else {
        pill.className = 'pill pill-off';
        txt.textContent = 'Xray остановлен';
      }
    }
    $('trafficEmpty').classList.add('hidden');
  }

  function renderTrafficEmpty(msg) {
    $('trafficRx').textContent = '—';
    $('trafficTx').textContent = '—';
    $('trafficTotals').textContent = '—';
    $('trafficIface').textContent = msg || '—';
    var pill = $('trafficState'), txt = $('trafficStateText');
    if (pill && txt) {
      pill.className = 'pill pill-muted';
      txt.textContent = 'нет данных';
    }
    var empty = $('trafficEmpty');
    if (empty) {
      empty.textContent = msg || 'Ожидание данных…';
      empty.classList.remove('hidden');
    }
    drawTraffic();
  }

  function drawTraffic() {
    var c = $('trafficChart');
    if (!c) return;
    var rect = c.getBoundingClientRect();
    var cssW = Math.max(280, Math.round(rect.width || c.clientWidth || 600));
    var cssH = Math.max(140, Math.round(rect.height || 180));
    var dpr = window.devicePixelRatio || 1;
    if (c.width !== Math.round(cssW * dpr) || c.height !== Math.round(cssH * dpr)) {
      c.width = Math.round(cssW * dpr);
      c.height = Math.round(cssH * dpr);
    }
    var ctx = c.getContext('2d');
    if (!ctx) return;
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, cssW, cssH);

    var padL = 8, padR = 8, padT = 14, padB = 20;
    var pw = cssW - padL - padR;
    var ph = cssH - padT - padB;
    var now = Date.now();
    var win = 180000;
    var start = now - win;
    var pts = S.traffic.history.filter(function (p) { return p.t >= start; });
    var max = 0;
    for (var i = 0; i < pts.length; i++) max = Math.max(max, pts[i].rx, pts[i].tx);
    var top = niceMax(max);
    if ($('trafficScale')) $('trafficScale').textContent = 'макс. ' + fmtSpeed(top);

    ctx.strokeStyle = 'rgba(231, 246, 234, 0.08)';
    ctx.lineWidth = 1;
    for (var g = 0; g <= 4; g++) {
      var gy = padT + ph - (g / 4) * ph;
      ctx.beginPath();
      ctx.moveTo(padL, gy);
      ctx.lineTo(cssW - padR, gy);
      ctx.stroke();
    }
    ctx.fillStyle = '#6f7a71';
    ctx.font = '11px Manrope, "Segoe UI", system-ui, sans-serif';
    ctx.textBaseline = 'alphabetic';
    ctx.textAlign = 'left';
    ctx.fillText('−3 мин', padL, cssH - 5);
    ctx.textAlign = 'center';
    ctx.fillText('−1:30', padL + pw / 2, cssH - 5);
    ctx.textAlign = 'right';
    ctx.fillText('сейчас', cssW - padR, cssH - 5);

    if (pts.length < 2) return;

    function point(p, key) {
      var x = padL + ((p.t - start) / win) * pw;
      var v = Math.max(0, Number(p[key]) || 0);
      var y = padT + ph - Math.min(1, v / top) * ph;
      return { x: x, y: y };
    }

    function segments() {
      var out = [], cur = [];
      for (var j = 0; j < pts.length; j++) {
        if (cur.length && pts[j].t - cur[cur.length - 1].t > 4000) {
          out.push(cur);
          cur = [];
        }
        cur.push(pts[j]);
      }
      if (cur.length) out.push(cur);
      return out;
    }

    function series(key, color, fill) {
      var segs = segments();
      for (var s = 0; s < segs.length; s++) {
        var seg = segs[s];
        if (seg.length < 2) continue;
        if (fill) {
          var first = point(seg[0], key);
          ctx.beginPath();
          ctx.moveTo(first.x, padT + ph);
          for (var a = 0; a < seg.length; a++) {
            var pa = point(seg[a], key);
            ctx.lineTo(pa.x, pa.y);
          }
          var lastFill = point(seg[seg.length - 1], key);
          ctx.lineTo(lastFill.x, padT + ph);
          ctx.closePath();
          var grad = ctx.createLinearGradient(0, padT, 0, padT + ph);
          grad.addColorStop(0, fill);
          grad.addColorStop(1, 'rgba(0, 0, 0, 0)');
          ctx.fillStyle = grad;
          ctx.fill();
        }
        ctx.beginPath();
        for (var b = 0; b < seg.length; b++) {
          var pb = point(seg[b], key);
          if (b === 0) ctx.moveTo(pb.x, pb.y);
          else ctx.lineTo(pb.x, pb.y);
        }
        ctx.strokeStyle = color;
        ctx.lineWidth = 2;
        ctx.lineJoin = 'round';
        ctx.lineCap = 'round';
        ctx.stroke();
      }
      var lastPt = point(pts[pts.length - 1], key);
      if (now - pts[pts.length - 1].t < 5000) {
        ctx.beginPath();
        ctx.arc(lastPt.x, lastPt.y, 3, 0, Math.PI * 2);
        ctx.fillStyle = color;
        ctx.fill();
      }
    }

    series('rx', '#5aa9ff', 'rgba(90, 169, 255, 0.18)');
    series('tx', '#50e89a', 'rgba(80, 232, 154, 0.14)');
  }

  /* ------------------------------------------------------------ servers */

  async function loadServers() {
    try {
      var d = await api('servers');
      S.servers = d;
      var ar = d.auto_select && d.auto_select.results;
      if (ar && typeof ar === 'object') {
        Object.keys(ar).forEach(function (id) {
          var r = ar[id];
          if (r && r.ok) S.speedResults[id] = r;
          else delete S.speedResults[id];
        });
      }
      renderServers();
    } catch (e) {
      if (!e.unauthorized) toast(e.message, 'err');
    }
  }

  function autoDecisionSummary(a) {
    var active = (S.servers && S.servers.active_server) || '';
    var activeSrv = active ? findServer(active) : null;
    var activeName = activeSrv ? activeSrv.name : active;
    var winner = a.last_winner_name || a.last_winner || '';
    var s = '';
    switch (a.last_decision) {
      case 'switched': s = 'Выбран и применён самый быстрый: ' + (winner || '—') + '.'; break;
      case 'kept': s = 'Лучшим остался активный: ' + (winner || activeName || '—') + '.'; break;
      case 'best-kept':
        s = 'Оставлен текущий: ' + (activeName || '—') + ' (' + (winner || 'лидер') + ' быстрее менее чем на 15%).';
        break;
      case 'no-working': s = 'Ни одно соединение не прошло тест.'; break;
      case 'no-candidates': s = 'Нет соединений, участвующих в автовыборе.'; break;
      case 'apply-failed': s = 'Не удалось применить лидера' + (winner ? ' ' + winner : '') + ' — остался текущий.'; break;
      case 'cancelled': s = 'Проверка отменена.'; break;
      default: s = ''; break;
    }
    if (s && a.last_trigger === 'failover') {
      s = 'После сбоя связи: ' + s.charAt(0).toLowerCase() + s.slice(1);
    }
    return s;
  }

  function autoHealthText(a) {
    if (!a || !a.enabled) return '';
    var h = a.health;
    if (!h || h.enabled === false) return 'Проверка доступности: ожидание первого замера…';
    if (h.stale) return 'Проверка доступности: нет свежих данных (последняя ' + fmtTime(h.ts) + ').';
    if (h.local) return 'Проверка доступности: локальный Xray не запущен — мониторинг ждёт (' + fmtTime(h.ts) + ').';
    if (h.ok === true) {
      var ms = Number(h.latency_ms || 0);
      return 'Доступность: OK' + (ms > 0 ? ' · ' + ms + ' мс' : '') + ' · проверка ' + fmtTime(h.ts) + '.';
    }
    if (h.ok === false) {
      if (a.running) return 'Активное соединение не отвечает — идёт проверка и выбор доступного…';
      return 'Активное соединение не отвечает · проверка ' + fmtTime(h.ts) + ' · переключение запускается автоматически.';
    }
    return 'Проверка доступности: ожидание…';
  }

  function autoStatusText(a) {
    if (!a) return 'Автовыбор недоступен.';
    var p = a.progress;
    if (a.running && p) {
      var total = Number(p.total || 0);
      var n = Number(p.done || 0) + 1;
      if (total && n > total) n = total;
      var cur = p.name ? (' · ' + p.name) : '';
      if (!a.enabled) return 'Выключение: завершается текущий тест (' + n + ' из ' + (total || '?') + cur + ')…';
      return 'Идёт проверка: ' + n + ' из ' + (total || '?') + cur + '…';
    }
    if (!a.enabled) {
      return 'Выключен. Включите, чтобы панель проверяла доступность каждые 30 с, раз в 3 часа тестировала отмеченные соединения и применяла самое быстрое.';
    }
    var parts = [];
    if (a.running) parts.push('Идёт проверка соединений…');
    else {
      var s = autoDecisionSummary(a);
      if (s) parts.push(s);
      else if (!a.last_run) parts.push('Первый тест ещё не выполнялся.');
    }
    if (a.last_run) {
      parts.push('Проверено: ' + fmtTime(a.last_run) + '.');
      var res = a.results || {};
      var tested = 0, ok = 0;
      ((S.servers && S.servers.subscriptions) || []).forEach(function (sub) {
        (sub.servers || []).forEach(function (srv) {
          var r = res[srv.id];
          if (r && Number(r.ts || 0) >= Number(a.last_run || 0)) {
            tested++;
            if (r.ok) ok++;
          }
        });
      });
      if (tested) parts.push('Прошли тест: ' + ok + ' из ' + tested + '.');
    }
    if (a.last_error) parts.push('Ошибка: ' + a.last_error + '.');
    return parts.join(' ');
  }

  function renderAutoSelect() {
    var checkbox = $('autoEnabled'), btn = $('autoRunBtn'), status = $('autoStatus');
    if (!checkbox || !btn || !status) return;
    var a = (S.servers && S.servers.auto_select) || { enabled: false, running: false, exclude: [], results: {} };
    checkbox.checked = !!a.enabled;
    checkbox.disabled = !!S.autoBusy;
    btn.disabled = !!S.autoBusy || !a.enabled || !!a.running;
    btn.textContent = a.running ? 'Идёт проверка…' : 'Проверить сейчас';
    status.textContent = autoStatusText(a);
    var healthEl = $('autoHealth');
    if (healthEl) {
      var h = a.health;
      var ht = autoHealthText(a);
      healthEl.textContent = ht;
      healthEl.classList.toggle('hidden', !ht);
      healthEl.classList.toggle('is-ok', !!(a.enabled && h && !h.stale && !h.local && h.ok === true));
      healthEl.classList.toggle('is-bad', !!(a.enabled && h && !h.stale && !h.local && h.ok === false));
    }
  }

  async function autoAction(body, okMsg, fast) {
    if (S.autoBusy) return false;
    S.autoBusy = true;
    renderServers();
    try {
      await api('auto', { method: 'POST', body: body });
      if (fast) S.autoFastUntil = Date.now() + 15000;
      if (okMsg) toast(okMsg, 'ok');
      await loadServers();
      syncAutoPoll();
      return true;
    } catch (e) {
      if (!e.unauthorized) toast(e.message || 'Ошибка автовыбора', 'err');
      renderServers();
      return false;
    } finally {
      S.autoBusy = false;
      renderServers();
      syncAutoPoll();
    }
  }

  async function setAutoMode(enabled) {
    enabled = !!enabled;
    await autoAction(
      { op: 'mode', enabled: enabled },
      enabled ? 'Автовыбор включён — запускаю проверку соединений' : 'Автовыбор выключен',
      enabled
    );
  }

  async function runAutoNow() {
    var a = (S.servers && S.servers.auto_select) || {};
    if (!a.enabled) { toast('Сначала включите автовыбор', 'err'); renderAutoSelect(); return; }
    if (a.running) { toast('Проверка уже выполняется', ''); renderAutoSelect(); return; }
    await autoAction({ op: 'run' }, 'Запускаю проверку соединений…', true);
  }

  async function setAutoPick(id, enabled) {
    enabled = !!enabled;
    var srv = findServer(id);
    var name = srv ? srv.name : id;
    await autoAction(
      { op: 'pick', id: id, enabled: enabled },
      name + (enabled ? ' участвует в автовыборе' : ' исключён из автовыбора'),
      false
    );
  }

  function pingClass(p) {
    if (p === null || p === undefined) return '';
    if (p <= 150) return ' ping-good';
    if (p <= 400) return ' ping-mid';
    return ' ping-bad';
  }

  function serverRow(srv, activeId, activeStale) {
    var isActive = srv.id === activeId;
    var isStale = isActive && !!activeStale;
    var auto = isAuto(srv);
    var pingHtml = auto
      ? '<span class="ping" title="TCP-пинг для авто-профиля не выполняется">—</span>'
      : (srv.ping === null || srv.ping === undefined)
        ? '<span class="ping" title="TCP-пинг не выполнялся">—</span>'
        : '<span class="ping' + pingClass(srv.ping) + '" title="TCP-подключение, ' + esc(fmtTime(srv.ping_ts)) + '">' + esc(srv.ping) + ' мс</span>';
    var addrHtml = auto ? esc(serverWhere(srv)) : (esc(srv.host) + ':' + esc(srv.port));
    var badgesHtml = auto
      ? '<span class="badge">Авто · балансировщик</span>' +
        '<span class="badge">Узлов: ' + esc(targetCount(srv)) + '</span>'
      : '<span class="badge">' + esc(String(srv.security || 'reality').toUpperCase()) + ' · ' + esc(String(srv.type).toUpperCase()) + '</span>' +
        '<span class="badge">SNI ' + esc(srv.sni || '—') + '</span>';
    var autoSel = (S.servers && S.servers.auto_select) || {};
    var inAuto = (autoSel.exclude || []).indexOf(srv.id) === -1;
    var sp = S.speedResults && S.speedResults[srv.id];
    var speedBadge = sp
      ? '<span class="badge badge-speed" title="Последний тест скорости через туннель, ' + esc(fmtTime(sp.ts)) + '">↓ ' + esc(fmtMbps(sp.down_mbps)) + ' · ↑ ' + esc(fmtMbps(sp.up_mbps)) + '</span>'
      : '';
    return '' +
      '<div class="server-row' + (isActive ? ' is-active' : '') + (isStale ? ' is-stale' : '') + '" data-server="' + esc(srv.id) + '">' +
        '<span class="server-radio" aria-hidden="true"></span>' +
        '<div class="server-info">' +
          '<div class="server-name">' + esc(srv.name) + '</div>' +
          '<div class="server-addr">' + addrHtml + '</div>' +
          '<div class="server-tags">' +
            badgesHtml +
            speedBadge +
            (isActive ? '<span class="badge badge-lime">Активен</span>' : '') +
            (isStale ? '<span class="badge badge-warn">Нужно применить заново</span>' : '') +
          '</div>' +
        '</div>' +
        '<div class="server-right">' + pingHtml + '</div>' +
        '<div class="server-actions">' +
          '<label class="switch-wrap switch-row" title="Участие в автовыборе: соединение тестируется и может быть выбрано автоматически">' +
            '<input type="checkbox" data-auto-pick="' + esc(srv.id) + '"' + (inAuto ? ' checked' : '') + (S.autoBusy ? ' disabled' : '') + '>' +
            '<span class="switch-slider"></span>' +
            '<span class="switch-label-text">' + (inAuto ? 'В автовыборе' : 'Исключён') + '</span>' +
          '</label>' +
          '<button class="btn btn-ghost btn-sm" type="button" data-probe="' + esc(srv.id) + '">Проверить</button>' +
          '<button class="btn btn-ghost btn-sm" type="button" data-speedtest="' + esc(srv.id) + '" title="Тест скорости через этот туннель (загрузка и отдача)">Скорость</button>' +
          (isActive && !isStale
            ? '<button class="btn btn-outline btn-sm" type="button" disabled>Применён</button>'
            : isStale
              ? '<button class="btn btn-lime btn-sm" type="button" data-apply="' + esc(srv.id) + '">Применить заново</button>'
              : '<button class="btn btn-lime btn-sm" type="button" data-apply="' + esc(srv.id) + '">Применить</button>') +
        '</div>' +
      '</div>';
  }

  function renderSubsManage() {
    var box = $('subsManageList');
    var card = $('subsManageCard');
    if (!box) return;
    var subs = (S.servers && S.servers.subscriptions) || [];
    if (card) card.classList.toggle('hidden', subs.length === 0);
    if (!subs.length) { box.innerHTML = ''; return; }
    var html = '';
    subs.forEach(function (sub) {
      var status = '';
      if (sub.last_status === 'error') status = '<span class="badge badge-err">Ошибка</span>';
      else if (sub.last_status === 'empty') status = '<span class="badge badge-warn">Пусто</span>';
      else if (sub.last_status === 'ok') status = '<span class="badge badge-lime">OK</span>';
      html += '' +
        '<div class="subs-manage-row">' +
          '<div class="subs-manage-info">' +
            '<div class="sub-name">' + esc(sub.name || sub.id || 'Подписка') + '</div>' +
            '<div class="sub-meta">Серверов: ' + esc((sub.servers || []).length) + ' · обновлено ' + esc(fmtTime(sub.last_fetch)) + '</div>' +
          '</div>' +
          '<div class="sub-actions">' + status +
            '<button class="btn btn-ghost btn-sm" type="button" data-sub-refresh="' + esc(sub.id) + '">Обновить</button>' +
            '<button class="btn btn-ghost btn-sm btn-danger-outline" type="button" data-sub-delete="' + esc(sub.id) + '">Удалить</button>' +
          '</div>' +
        '</div>';
    });
    box.innerHTML = html;
  }

  function subAutoStatusText(a) {
    var subs = (S.servers && S.servers.subscriptions) || [];
    if (!subs.length) return 'Нет подписок для автообновления.';
    if (!a) return 'Автообновление недоступно.';
    if (a.running) {
      if (a.running_kind === 'manual') return 'Идёт ручное обновление подписок…';
      return 'Идёт автообновление подписок…';
    }
    if (!a.enabled) {
      return 'Выключено. Подписки обновляются только вручную кнопкой «Обновить подписки».';
    }
    var parts = [];
    var total = Number(a.last_total || 0), ok = Number(a.last_ok || 0), fail = Number(a.last_fail || 0);
    if (a.last_run) {
      if (a.last_status === 'ok') parts.push('Обновлено ' + fmtTime(a.last_run) + ': все подписки в порядке' + (total ? ' (' + ok + ' из ' + total + ')' : '') + '.');
      else if (a.last_status === 'partial') parts.push('Обновлено ' + fmtTime(a.last_run) + ': успешно ' + ok + ' из ' + total + ', ошибок ' + fail + '.');
      else if (a.last_status === 'empty') parts.push('Обновление ' + fmtTime(a.last_run) + ': подписок не найдено.');
      else parts.push('Ошибка обновления ' + fmtTime(a.last_run) + (total ? ' (' + ok + ' из ' + total + ')' : '') + '.');
      if (a.last_error) parts.push('Причина: ' + a.last_error + '.');
    } else {
      parts.push('Включено — первое обновление ещё не выполнялось.');
    }
    var nr = Number(a.next_run || 0), now = Number(a.now || 0);
    if (nr > 0 && now > 0) {
      if (nr <= now + 1) parts.push('Обновление запланировано на ближайшую минуту.');
      else parts.push('Следующее обновление: ' + fmtTime(nr) + '.');
    }
    return parts.join(' ');
  }

  function renderSubAuto() {
    var card = $('subAutoCard');
    if (!card) return;
    var subs = (S.servers && S.servers.subscriptions) || [];
    card.classList.toggle('hidden', subs.length === 0);
    if (!subs.length) return;
    var a = (S.servers && S.servers.sub_auto) || { enabled: false, interval: 21600, running: false, last_run: 0, last_status: '', last_error: '', last_ok: 0, last_fail: 0, last_total: 0, next_run: 0, now: 0 };
    var cb = $('subAutoEnabled'), sel = $('subAutoInterval'), st = $('subAutoStatus');
    if (cb) { cb.checked = !!a.enabled; cb.disabled = !!S.subAutoBusy; }
    if (sel) {
      var iv = String(a.interval || 21600);
      sel.value = iv;
      if (sel.value !== iv) sel.value = '21600';
      sel.disabled = !!S.subAutoBusy || !!a.running;
    }
    if (st) {
      st.textContent = subAutoStatusText(a);
      st.className = 'auto-status' +
        ((a.enabled && !a.running && a.last_status === 'ok') ? ' is-ok' : '') +
        ((a.enabled && !a.running && (a.last_status === 'partial' || a.last_status === 'error')) ? ' is-bad' : '');
    }
  }

  async function subAutoAction(body, okMsg) {
    if (S.subAutoBusy) return false;
    S.subAutoBusy = true;
    renderSubAuto();
    try {
      var d = await api('subscriptions/auto', { method: 'POST', body: body });
      if (d && d.sub_auto) {
        if (!S.servers) S.servers = {};
        S.servers.sub_auto = d.sub_auto;
      }
      if (okMsg) toast(okMsg, 'ok');
      S.subAutoFastUntil = Date.now() + 12000;
      await loadServers();
      syncAutoPoll();
      return true;
    } catch (e) {
      if (!e.unauthorized) toast(e.message || 'Ошибка автообновления подписок', 'err');
      renderSubAuto();
      return false;
    } finally {
      S.subAutoBusy = false;
      renderSubAuto();
      syncAutoPoll();
    }
  }

  async function setSubAutoEnabled(enabled) {
    enabled = !!enabled;
    await subAutoAction({ enabled: enabled }, enabled ? 'Автообновление подписок включено' : 'Автообновление подписок выключено');
  }

  async function setSubAutoInterval(sel) {
    var iv = parseInt(sel.value, 10);
    if (!isFinite(iv)) { renderSubAuto(); return; }
    var labels = { 3600: 'каждый час', 10800: 'каждые 3 часа', 21600: 'каждые 6 часов', 43200: 'каждые 12 часов', 86400: 'раз в сутки' };
    await subAutoAction({ interval: iv }, 'Автообновление подписок: ' + (labels[iv] || (iv + ' с')));
  }

  function autoApplyStatusText(a) {
    var subs = (S.servers && S.servers.subscriptions) || [];
    if (!subs.length) return 'Нет подписок.';
    if (!a) return 'Автоприменение недоступно.';
    if (!a.enabled) {
      return 'Выключено. Если параметры активного сервера изменятся в подписке, его нужно будет применить вручную.';
    }
    var parts = [];
    var nm = a.last_server_name || a.last_server || '';
    if (a.last_run) {
      if (a.last_status === 'ok') {
        parts.push('Активный сервер' + (nm ? ' «' + nm + '»' : '') + ' применён заново ' + fmtTime(a.last_run) + ' — параметры в подписке изменились.');
      } else if (a.last_status === 'error') {
        parts.push('Не удалось применить' + (nm ? ' «' + nm + '»' : '') + ' ' + fmtTime(a.last_run) + '.');
        if (a.last_error) parts.push('Причина: ' + a.last_error + '.');
        var rt = Number(a.retry_at || 0);
        if (rt > 0) parts.push('Повтор не раньше ' + fmtTime(rt) + '.');
      }
    }
    if (!parts.length) {
      parts.push('Включено. Активный сервер будет применён заново автоматически, если его параметры изменятся в подписке.');
    }
    return parts.join(' ');
  }

  function renderAutoApply() {
    var card = $('autoApplyCard');
    if (!card) return;
    var subs = (S.servers && S.servers.subscriptions) || [];
    card.classList.toggle('hidden', subs.length === 0);
    if (!subs.length) return;
    var a = (S.servers && S.servers.auto_apply) || { enabled: true, last_run: 0, last_status: '', last_error: '', last_server: '', last_server_name: '', last_trigger: '', retry_at: 0 };
    var cb = $('autoApplyEnabled'), st = $('autoApplyStatus');
    if (cb) { cb.checked = a.enabled !== false; cb.disabled = !!S.autoApplyBusy; }
    if (st) {
      st.textContent = autoApplyStatusText(a);
      st.className = 'auto-status' +
        ((a.enabled !== false && a.last_status === 'ok') ? ' is-ok' : '') +
        ((a.enabled !== false && a.last_status === 'error') ? ' is-bad' : '');
    }
  }

  async function setAutoApplyEnabled(enabled) {
    if (S.autoApplyBusy) return;
    enabled = !!enabled;
    S.autoApplyBusy = true;
    renderAutoApply();
    try {
      var d = await api('auto-apply', { method: 'POST', body: { enabled: enabled } });
      if (d && d.auto_apply) {
        if (!S.servers) S.servers = {};
        S.servers.auto_apply = d.auto_apply;
      }
      toast(enabled ? 'Автоприменение включено' : 'Автоприменение выключено', 'ok');
      S.subAutoFastUntil = Date.now() + 12000;
      await Promise.all([loadServers(), loadStatus(true)]);
      syncAutoPoll();
    } catch (e) {
      if (!e.unauthorized) toast(e.message || 'Ошибка автоприменения', 'err');
      renderAutoApply();
    } finally {
      S.autoApplyBusy = false;
      renderAutoApply();
      syncAutoPoll();
    }
  }

  /* ------------------------------------------------------------ app self-update */

  function appUpdateStatusText(u) {
    if (!u) return 'Статус обновлений недоступен.';
    if (u.running) {
      if (u.running_kind === 'manual') return 'Устанавливается обновление из GitHub… Панель перезапустится автоматически.';
      if (u.running_kind === 'check') return 'Проверка обновлений…';
      return 'Автообновление: проверка и установка обновления…';
    }
    var parts = [];
    if (u.check_error) parts.push('Не удалось проверить обновления: ' + u.check_error + '.');
    if (u.available) {
      parts.push('Доступно обновление: ' + (u.local_version || '?') + ' → ' + (u.remote_version || '?') + '.');
    } else if (u.last_check && !u.check_error) {
      parts.push('Установлена последняя версия' + (u.remote_version ? ' (' + u.remote_version + ')' : '') + '.');
    } else if (!u.last_check) {
      parts.push('Проверка ещё не выполнялась.');
    }
    if (u.last_run) {
      if (u.last_status === 'ok') parts.push('Обновлено ' + fmtTime(u.last_run) + (u.last_to ? ' до ' + u.last_to : '') + '.');
      else if (u.last_status === 'error') parts.push('Ошибка обновления ' + fmtTime(u.last_run) + (u.last_error ? ': ' + u.last_error : '') + '.');
    }
    if (u.enabled) {
      var nr = Number(u.next_check || 0), now = Number(u.now || 0);
      if (nr > 0 && now > 0) {
        if (nr <= now + 1) parts.push('Автопроверка запланирована на ближайшие 10 минут.');
        else parts.push('Следующая автопроверка: ' + fmtTime(nr) + '.');
      }
    } else {
      parts.push('Автообновление выключено.');
    }
    return parts.join(' ');
  }

  function renderAppUpdate() {
    var u = S.appUpdate || {};
    var verEl = $('appUpdateVersion'), st = $('appUpdateStatus');
    if (verEl) verEl.textContent = 'v' + (u.local_version || '—');
    if (st) {
      st.textContent = appUpdateStatusText(u);
      st.className = 'auto-status' +
        ((u.available && !u.running) ? ' is-ok' : '') +
        (((u.check_error || (u.last_status === 'error' && u.last_run)) && !u.running) ? ' is-bad' : '');
    }
    var cb = $('appUpdateEnabled'), sel = $('appUpdateInterval'), chk = $('appUpdateCheckBtn'), run = $('appUpdateRunBtn');
    if (cb) { cb.checked = !!u.enabled; cb.disabled = !!S.appUpdateBusy || !!u.running; }
    if (sel) {
      var iv = String(u.interval || 21600);
      sel.value = iv;
      if (sel.value !== iv) sel.value = '21600';
      sel.disabled = !!S.appUpdateBusy || !!u.running;
    }
    if (chk) {
      chk.disabled = !!S.appUpdateBusy || !!u.running;
      chk.textContent = (S.appUpdateBusy && S.appUpdateAction === 'check') ? 'Проверяю…' : 'Проверить обновления';
    }
    if (run) {
      run.disabled = !!S.appUpdateBusy || !!u.running || !u.available;
      run.textContent = (u.running && u.running_kind === 'manual') ? 'Обновляю…' : 'Обновить панель';
    }
  }

  async function loadAppUpdate(silent) {
    if (!S.authed) return null;
    try {
      var d = await api('update');
      var prev = S.appUpdate || {};
      S.appUpdate = d;
      var base = S.appUpdateBase;
      if (!base && d.local_version) { S.appUpdateBase = d.local_version; base = d.local_version; }
      if (prev.running && !d.running) S.appUpdateFastUntil = 0;
      if (base && d.local_version && d.local_version !== base && !d.running && !S.appUpdateReloading) {
        S.appUpdateReloading = true;
        toast('Панель обновлена до ' + d.local_version + '. Перезагружаю…', 'ok');
        renderAppUpdate();
        setTimeout(function () { location.reload(); }, 1200);
        return d;
      }
      if (prev.running && !d.running && d.last_run !== (prev.last_run || 0)) {
        if (d.last_status === 'error') toast('Не удалось обновить панель: ' + (d.last_error || 'ошибка'), 'err');
        else if (d.last_status === 'ok') toast('Обновление панели завершено', 'ok');
      }
      renderAppUpdate();
      syncAppUpdatePoll();
      return d;
    } catch (e) {
      if (!silent && !e.unauthorized && !e.network) toast(e.message || 'Не удалось получить статус обновлений', 'err');
      return null;
    }
  }

  function syncAppUpdatePoll() {
    if (!S.authed) return;
    var u = S.appUpdate || {};
    var need = !!u.running || (S.appUpdateFastUntil > Date.now());
    if (need && !S.updateTimer) {
      S.updateTimer = setInterval(function () {
        if (S.authed && !document.hidden) loadAppUpdate(true);
      }, 2500);
    } else if (!need && S.updateTimer) {
      clearInterval(S.updateTimer);
      S.updateTimer = null;
    }
  }

  async function checkAppUpdate() {
    if (S.appUpdateBusy) return;
    S.appUpdateBusy = true;
    S.appUpdateAction = 'check';
    renderAppUpdate();
    try {
      var d = await api('update/check', { method: 'POST', body: {} });
      if (d.app_update) S.appUpdate = d.app_update;
      if (!S.appUpdateBase && S.appUpdate && S.appUpdate.local_version) S.appUpdateBase = S.appUpdate.local_version;
      if (S.appUpdate && S.appUpdate.available) toast('Доступно обновление: ' + (S.appUpdate.remote_version || ''), 'ok');
      else toast('Обновлений нет — установлена последняя версия', 'ok');
    } catch (e) {
      if (!e.unauthorized) {
        toast(e.message || 'Не удалось проверить обновления', 'err');
        if (e.data && e.data.app_update) S.appUpdate = e.data.app_update;
        else { try { S.appUpdate = await api('update'); } catch (e2) {} }
      }
    } finally {
      S.appUpdateBusy = false;
      S.appUpdateAction = '';
      renderAppUpdate();
      syncAppUpdatePoll();
    }
  }

  async function runAppUpdate() {
    if (S.appUpdateBusy) return;
    var u = S.appUpdate || {};
    if (u.running) { toast('Обновление уже выполняется', ''); return; }
    if (!u.available) { toast('Обновлений нет', ''); return; }
    if (!S.appUpdateBase && u.local_version) S.appUpdateBase = u.local_version;
    S.appUpdateBusy = true;
    S.appUpdateAction = 'run';
    renderAppUpdate();
    try {
      var d = await api('update/run', { method: 'POST', body: {} });
      if (d.app_update) S.appUpdate = d.app_update;
      if (S.appUpdate) { S.appUpdate.running = true; S.appUpdate.running_kind = 'manual'; }
      S.appUpdateFastUntil = Date.now() + 180000;
      toast('Обновление запущено. Панель перезапустится автоматически…', 'ok');
    } catch (e) {
      if (!e.unauthorized) toast(e.message || 'Не удалось запустить обновление', 'err');
    } finally {
      S.appUpdateBusy = false;
      S.appUpdateAction = '';
      renderAppUpdate();
      syncAppUpdatePoll();
    }
  }

  async function setAppUpdateEnabled(enabled) {
    enabled = !!enabled;
    if (S.appUpdateBusy) return;
    S.appUpdateBusy = true;
    renderAppUpdate();
    try {
      var d = await api('update/auto', { method: 'POST', body: { enabled: enabled } });
      if (d.app_update) S.appUpdate = d.app_update;
      if (!S.appUpdateBase && S.appUpdate && S.appUpdate.local_version) S.appUpdateBase = S.appUpdate.local_version;
      toast(enabled ? 'Автообновление панели включено' : 'Автообновление панели выключено', 'ok');
      if (enabled) S.appUpdateFastUntil = Date.now() + 60000;
      else S.appUpdateFastUntil = 0;
    } catch (e) {
      if (!e.unauthorized) toast(e.message || 'Не удалось изменить автообновление панели', 'err');
    } finally {
      S.appUpdateBusy = false;
      renderAppUpdate();
      syncAppUpdatePoll();
    }
  }

  async function setAppUpdateInterval(sel) {
    var iv = parseInt(sel.value, 10);
    if (!isFinite(iv)) { renderAppUpdate(); return; }
    if (S.appUpdateBusy) { renderAppUpdate(); return; }
    var labels = { 3600: 'каждый час', 10800: 'каждые 3 часа', 21600: 'каждые 6 часов', 43200: 'каждые 12 часов', 86400: 'раз в сутки' };
    S.appUpdateBusy = true;
    renderAppUpdate();
    try {
      var d = await api('update/auto', { method: 'POST', body: { interval: iv } });
      if (d.app_update) S.appUpdate = d.app_update;
      toast('Автообновление панели: ' + (labels[iv] || (iv + ' с')), 'ok');
      if (S.appUpdate && S.appUpdate.enabled) S.appUpdateFastUntil = Date.now() + 60000;
    } catch (e) {
      if (!e.unauthorized) toast(e.message || 'Не удалось изменить интервал обновления панели', 'err');
    } finally {
      S.appUpdateBusy = false;
      renderAppUpdate();
      syncAppUpdatePoll();
    }
  }

  /* ------------------------------------------------------------ Xray core update */

  function xrayUpdateSourceLabel(u) {
    if (u.source === 'light') return 'облегчённая сборка HRENAVIGATOR';
    if (u.source === 'official') return 'официальная сборка XTLS/Xray-core';
    return '';
  }

  function xrayUpdateStatusText(u) {
    if (!u) return 'Статус обновления Xray недоступен.';
    if (u.running) {
      if (u.running_kind === 'check') return 'Проверка версии Xray…';
      return 'Скачивание и установка Xray… Xray будет перезапущен.';
    }
    var parts = [];
    if (u.check_error) parts.push('Не удалось проверить Xray: ' + u.check_error + '.');
    var cur = u.local_version || '—';
    if (u.available) {
      var src = xrayUpdateSourceLabel(u);
      parts.push('Установлен Xray ' + cur + '. Доступно обновление: ' + (u.target_version || '?') + (src ? ' (' + src + ')' : '') + '.');
    } else if (u.last_check && !u.check_error) {
      parts.push('Установлена последняя версия Xray (' + cur + ')' + (u.latest_version && u.latest_version !== cur ? '; официальная последняя: ' + u.latest_version : '') + '.');
    } else if (!u.last_check) {
      parts.push('Проверка версии Xray ещё не выполнялась.');
    }
    if (u.last_run) {
      if (u.last_status === 'ok') parts.push('Обновлено ' + fmtTime(u.last_run) + (u.last_to ? ' до ' + u.last_to : '') + '.');
      else if (u.last_status === 'error') parts.push('Ошибка обновления ' + fmtTime(u.last_run) + (u.last_error ? ': ' + u.last_error : '') + '.');
    }
    return parts.join(' ');
  }

  function renderXrayUpdate() {
    var u = S.xrayUpdate || {};
    var verEl = $('xrayUpdateVersion'), st = $('xrayUpdateStatus');
    if (verEl) verEl.textContent = 'v' + (u.local_version || '—');
    if (st) {
      st.textContent = xrayUpdateStatusText(u);
      st.className = 'auto-status' +
        ((u.available && !u.running) ? ' is-ok' : '') +
        (((u.check_error || (u.last_status === 'error' && u.last_run)) && !u.running) ? ' is-bad' : '');
    }
    var chk = $('xrayUpdateCheckBtn'), run = $('xrayUpdateRunBtn');
    if (chk) {
      chk.disabled = !!S.xrayUpdateBusy || !!u.running;
      chk.textContent = (S.xrayUpdateBusy && S.xrayUpdateAction === 'check') ? 'Проверяю…' : 'Проверить Xray';
    }
    if (run) {
      run.disabled = !!S.xrayUpdateBusy || !!u.running || !u.available;
      run.textContent = (u.running && u.running_kind === 'manual') ? 'Обновляю…' : 'Обновить Xray';
    }
  }

  async function loadXrayUpdate(silent) {
    if (!S.authed) return null;
    try {
      var d = await api('xray-update');
      var prev = S.xrayUpdate || {};
      S.xrayUpdate = d;
      if (prev.running && !d.running) S.xrayUpdateFastUntil = 0;
      if (prev.running && !d.running && d.last_run !== (prev.last_run || 0)) {
        if (d.last_status === 'error') toast('Не удалось обновить Xray: ' + (d.last_error || 'ошибка'), 'err');
        else if (d.last_status === 'ok') toast('Xray обновлён' + (d.last_to ? ' до ' + d.last_to : ''), 'ok');
      }
      renderXrayUpdate();
      syncXrayUpdatePoll();
      return d;
    } catch (e) {
      if (!silent && !e.unauthorized && !e.network) toast(e.message || 'Не удалось получить статус Xray', 'err');
      return null;
    }
  }

  function syncXrayUpdatePoll() {
    if (!S.authed) return;
    var u = S.xrayUpdate || {};
    var need = !!u.running || (S.xrayUpdateFastUntil > Date.now());
    if (need && !S.xrayUpdateTimer) {
      S.xrayUpdateTimer = setInterval(function () {
        if (S.authed && !document.hidden && S.view === 'control') loadXrayUpdate(true);
      }, 2500);
    } else if (!need && S.xrayUpdateTimer) {
      clearInterval(S.xrayUpdateTimer);
      S.xrayUpdateTimer = null;
    }
  }

  async function checkXrayUpdate() {
    if (S.xrayUpdateBusy) return;
    S.xrayUpdateBusy = true;
    S.xrayUpdateAction = 'check';
    renderXrayUpdate();
    try {
      var d = await api('xray-update/check', { method: 'POST', body: {} });
      if (d.xray_update) S.xrayUpdate = d.xray_update;
      if (S.xrayUpdate && S.xrayUpdate.available) toast('Доступно обновление Xray: ' + (S.xrayUpdate.target_version || ''), 'ok');
      else toast('Xray не требует обновления', 'ok');
    } catch (e) {
      if (!e.unauthorized) {
        toast(e.message || 'Не удалось проверить Xray', 'err');
        if (e.data && e.data.xray_update) S.xrayUpdate = e.data.xray_update;
        else { try { S.xrayUpdate = await api('xray-update'); } catch (e2) {} }
      }
    } finally {
      S.xrayUpdateBusy = false;
      S.xrayUpdateAction = '';
      renderXrayUpdate();
      syncXrayUpdatePoll();
    }
  }

  async function runXrayUpdate() {
    if (S.xrayUpdateBusy) return;
    var u = S.xrayUpdate || {};
    if (u.running) { toast('Обновление Xray уже выполняется', ''); return; }
    if (!u.available) { toast('Xray не требует обновления', ''); return; }
    if (!confirm('Обновить Xray ' + (u.local_version || '') + ' → ' + (u.target_version || '') + '? Xray будет перезапущен, соединение прервётся на несколько секунд.')) return;
    S.xrayUpdateBusy = true;
    S.xrayUpdateAction = 'run';
    renderXrayUpdate();
    try {
      var d = await api('xray-update/run', { method: 'POST', body: {} });
      if (d.xray_update) S.xrayUpdate = d.xray_update;
      if (S.xrayUpdate) { S.xrayUpdate.running = true; S.xrayUpdate.running_kind = 'manual'; }
      S.xrayUpdateFastUntil = Date.now() + 180000;
      toast('Обновление Xray запущено…', 'ok');
    } catch (e) {
      if (!e.unauthorized) toast(e.message || 'Не удалось запустить обновление Xray', 'err');
    } finally {
      S.xrayUpdateBusy = false;
      S.xrayUpdateAction = '';
      renderXrayUpdate();
      syncXrayUpdatePoll();
    }
  }

  function renderServers() {
    renderAutoSelect();
    renderSubAuto();
    renderAutoApply();
    var data = S.servers;
    var box = $('subsList');
    if (!data) { syncAutoPoll(); return; }
    renderSubsManage();
    var subs = data.subscriptions || [];
    $('emptyServers').classList.toggle('hidden', subs.length > 0);
    if (!subs.length) { box.innerHTML = ''; syncAutoPoll(); return; }
    var html = '';
    subs.forEach(function (sub) {
      var note = '';
      var autoCount = (sub.servers || []).filter(isAuto).length;
      if (sub.last_status === 'error') note = '<div class="sub-note err">' + esc(sub.last_error || 'Ошибка обновления подписки') + '. Показаны сохранённые серверы.</div>';
      else if (sub.last_status === 'empty') note = '<div class="sub-note">' + esc(sub.last_error || 'Нет поддерживаемых серверов') + '.</div>';
      else if (sub.skipped > 0) note = '<div class="sub-note">Пропущено ссылок: ' + esc(sub.skipped) + ' (неподдерживаемый формат).</div>';
      html += '' +
        '<div class="card sub-group" data-sub="' + esc(sub.id) + '">' +
          '<div class="sub-head">' +
            '<div class="sub-title-wrap">' +
              '<div class="sub-name">' + esc(sub.name) + '</div>' +
              '<div class="sub-meta">Серверов: ' + esc((sub.servers || []).length) + (autoCount ? ' (авто: ' + esc(autoCount) + ')' : '') + ' · обновлено ' + esc(fmtTime(sub.last_fetch)) + '</div>' +
            '</div>' +
            '<div class="sub-actions">' +
              '<button class="btn btn-ghost btn-sm" type="button" data-sub-refresh="' + esc(sub.id) + '">Обновить</button>' +
              '<button class="btn btn-ghost btn-sm btn-danger-outline" type="button" data-sub-delete="' + esc(sub.id) + '">Удалить</button>' +
            '</div>' +
          '</div>' + note +
          (sub.servers || []).map(function (srv) { return serverRow(srv, data.active_server, data.active_stale); }).join('') +
        '</div>';
    });
    box.innerHTML = html;
    syncAutoPoll();
  }

  function findServer(id) {
    var subs = (S.servers && S.servers.subscriptions) || [];
    for (var i = 0; i < subs.length; i++) {
      for (var j = 0; j < subs[i].servers.length; j++) if (subs[i].servers[j].id === id) return subs[i].servers[j];
    }
    return null;
  }

  function showProbe(res, srvName) {
    var box = $('probeResult');
    box.classList.remove('hidden', 'ok', 'err');
    var prefix = srvName ? ('<b>' + esc(srvName) + '</b> · ') : '';
    if (res && res.ok) {
      box.classList.add('ok');
      box.innerHTML = prefix + 'Туннель работает: внешний IP <b>' + esc(res.ip) + '</b>' +
        (res.loc ? ' · регион <b>' + esc(res.loc) + '</b>' : '') +
        ' · проверено через ' + esc(res.via || 'SOCKS') + '.';
    } else {
      box.classList.add('err');
      box.innerHTML = prefix + 'Проверка не удалась: ' + esc((res && res.error) || 'неизвестная ошибка');
    }
  }

  async function applyServer(id, btn) {
    setBusy(btn, true);
    try {
      var d = await api('apply', { method: 'POST', body: { id: id } });
      if (d.running) toast('Сервер применён, Xray перезапущен', 'ok');
      else toast('Сервер применён. Xray остановлен — запустите XKeen.', 'ok');
      await Promise.all([loadServers(), loadStatus(true)]);
      if (S.servers && S.servers.active_server) {
        var s = findServer(S.servers.active_server);
        $('probeResult').classList.add('hidden');
        if (s) toast('Активный сервер: ' + s.name, 'ok');
      }
    } catch (e) {
      if (!e.unauthorized) toast('Не удалось применить: ' + e.message, 'err');
    } finally {
      setBusy(btn, false);
    }
  }

  async function probeServer(id, btn) {
    var srv = findServer(id);
    setBusy(btn, true);
    var box = $('probeResult');
    box.classList.remove('hidden', 'ok', 'err');
    box.innerHTML = 'Проверка ' + (srv ? '<b>' + esc(srv.name) + '</b>' : 'сервера') + ': запускаю временный локальный Xray…';
    try {
      var d = await api('probe', { method: 'POST', body: { id: id } });
      showProbe(d, srv ? srv.name : '');
      if (d.ok) toast('Соединение работает: ' + d.ip, 'ok');
      else toast('Проверка не удалась: ' + (d.error || ''), 'err');
    } catch (e) {
      if (!e.unauthorized) { showProbe({ ok: false, error: e.message }, srv ? srv.name : ''); }
    } finally {
      setBusy(btn, false);
    }
  }

  async function probeActive(btn) {
    if (!S.servers || !S.servers.active_server) { toast('Сначала примените сервер', 'err'); return; }
    await probeServer(S.servers.active_server, btn);
  }

  async function speedTestServer(id, btn) {
    if (S.speedBusy) { toast('Тест скорости уже выполняется', ''); return; }
    var srv = findServer(id);
    S.speedBusy = true;
    var btns = document.querySelectorAll('[data-speedtest]');
    for (var i = 0; i < btns.length; i++) btns[i].setAttribute('disabled', 'disabled');
    setBusy(btn, true);
    try {
      var d = await api('speedtest', { method: 'POST', body: { id: id } });
      if (d && d.ok) {
        S.speedResults[id] = d;
        renderServers();
        toast((srv ? srv.name + ': ' : '') + '↓ ' + fmtMbps(d.down_mbps) + ' · ↑ ' + fmtMbps(d.up_mbps), 'ok');
      } else {
        toast('Тест скорости не удался: ' + ((d && d.error) || 'неизвестная ошибка'), 'err');
      }
    } catch (e) {
      if (!e.unauthorized) toast('Тест скорости не удался: ' + e.message, 'err');
    } finally {
      S.speedBusy = false;
      var nowBtns = document.querySelectorAll('[data-speedtest]');
      for (var j = 0; j < nowBtns.length; j++) nowBtns[j].removeAttribute('disabled');
      setBusy(btn, false);
    }
  }

  async function pingAll(btn) {
    if (S.pingBusy) return;
    if (!S.servers || !S.servers.subscriptions.length) { if (btn) toast('Нет серверов для проверки'); return; }
    var regularCount = 0;
    S.servers.subscriptions.forEach(function (sub) {
      (sub.servers || []).forEach(function (srv) { if (!isAuto(srv)) regularCount++; });
    });
    if (!regularCount) { if (btn) toast('Нет серверов для TCP-пинга'); return; }
    S.pingBusy = true;
    setBusy(btn, true);
    var buttons = document.querySelectorAll('#pingAllBtn, [data-probe]');
    for (var i = 0; i < buttons.length; i++) buttons[i].setAttribute('disabled', 'disabled');
    try {
      var d = await api('ping', { method: 'POST', body: {} });
      var pings = d.pings || {};
      var count = 0, online = 0;
      Object.keys(pings).forEach(function (k) { count++; if (pings[k] !== null) online++; });
      toast('TCP-пинг: ' + online + ' из ' + count + ' отвечают', online > 0 ? 'ok' : 'err');
      await loadServers();
      // ping is informational only; do not change active state
    } catch (e) {
      if (!e.unauthorized) toast(e.message, 'err');
    } finally {
      S.pingBusy = false;
      setBusy(btn, false);
      renderServers();
    }
  }

  async function refreshSubs(id, btn) {
    setBusy(btn, true);
    try {
      var d = await api('subscriptions/refresh', { method: 'POST', body: id ? { id: id } : {} });
      var results = d.results || [];
      var okCount = 0, errors = [];
      results.forEach(function (r) { if (r.ok) okCount++; else errors.push(r.error || 'ошибка'); });
      if (okCount) toast('Подписки обновлены: ' + okCount + (errors.length ? (', ошибок: ' + errors.length) : ''), errors.length ? '' : 'ok');
      if (errors.length) toast(errors.join('; '), 'err');
      await Promise.all([loadServers(), loadStatus(true)]);
    } catch (e) {
      if (!e.unauthorized) toast('Не удалось обновить: ' + e.message, 'err');
    } finally {
      setBusy(btn, false);
    }
  }

  async function deleteSub(id, btn) {
    var name = id;
    var subs = (S.servers && S.servers.subscriptions) || [];
    for (var i = 0; i < subs.length; i++) if (subs[i].id === id) name = subs[i].name;
    if (!window.confirm('Удалить подписку «' + name + '» и все её серверы из панели? Конфиг Xray на роутере не изменится.')) return;
    setBusy(btn, true);
    try {
      await api('subscriptions/delete', { method: 'POST', body: { id: id } });
      toast('Подписка удалена', 'ok');
      await Promise.all([loadServers(), loadStatus(true)]);
    } catch (e) {
      if (!e.unauthorized) toast('Не удалось удалить: ' + e.message, 'err');
      setBusy(btn, false);
    }
  }

  /* ------------------------------------------------------------ xkeen */

  async function xkeenAction(action) {
    if (action === 'stop' && !window.confirm('Остановить Xray/XKeen? Клиенты, использующие прокси, потеряют доступ к туннелю.')) return;
    setGroupBusy('[data-xkeen]', true);
    try {
      var d = await api('xkeen', { method: 'POST', body: { action: action } });
      var labels = { start: 'запуск', stop: 'остановка', restart: 'перезапуск' };
      if (d.ok) {
        if (action === 'stop') toast('Xray остановлен', 'ok');
        else if (d.running) toast('XKeen: ' + labels[action] + ' выполнен, Xray работает', 'ok');
        else toast('XKeen: ' + labels[action] + ' выполнен, но Xray не запущен', 'err');
      } else {
        toast('XKeen: ошибка (' + labels[action] + '). ' + (d.output || '').slice(0, 400), 'err');
      }
      await loadStatus(true);
      if (action !== 'stop') await loadServers();
    } catch (e) {
      if (!e.unauthorized) toast('Ошибка управления XKeen: ' + e.message, 'err');
    } finally {
      setGroupBusy('[data-xkeen]', false);
    }
  }

  /* ------------------------------------------------------------ logs */

  async function loadLogs(silent) {
    var req = ++S.logReq;
    try {
      var d = await api('logs?lines=200');
      if (req !== S.logReq) return;
      var content = '';
      if (S.logTab === 'xray') {
        $('logPath').textContent = d.xray_file || '/opt/var/log/xray/error.log';
        content = d.xray || '';
        if (!content) content = d.xray_exists ? '(лог Xray пуст)' : '(файл лога Xray ещё не создан — Xray не запускался)';
      } else {
        $('logPath').textContent = '/opt/var/log/hrenvpn-xray/panel.log';
        content = d.panel || '(лог панели пуст)';
      }
      $('logContent').textContent = content;
      $('logTabXray').className = 'btn btn-sm ' + (S.logTab === 'xray' ? 'btn-outline' : 'btn-ghost');
      $('logTabPanel').className = 'btn btn-sm ' + (S.logTab === 'panel' ? 'btn-outline' : 'btn-ghost');
    } catch (e) {
      if (!silent && !e.unauthorized) $('logContent').textContent = 'Ошибка загрузки логов: ' + e.message;
    }
  }

  /* ------------------------------------------------------------ forms */

  async function onLogin(ev) {
    ev.preventDefault();
    var login = $('loginUser').value.trim();
    var pass = $('loginPass').value;
    var errBox = $('loginError');
    var btn = $('loginBtn');
    errBox.classList.add('hidden');
    if (!login || !pass) return;
    setBusy(btn, true);
    try {
      await api('login', { method: 'POST', body: { login: login, password: pass } });
      $('loginPass').value = '';
      await showApp();
    } catch (e) {
      errBox.textContent = e.message || 'Ошибка входа';
      errBox.classList.remove('hidden');
    } finally {
      setBusy(btn, false);
    }
  }

  async function onLogout() {
    try { await api('logout', { method: 'POST', body: {} }); } catch (e) {}
    showLogin();
  }

  async function onAddSub(ev) {
    ev.preventDefault();
    var name = $('subName').value.trim();
    var url = $('subUrl').value.trim();
    var errBox = $('addSubError'), infoBox = $('addSubInfo'), btn = $('addSubBtn');
    errBox.classList.add('hidden');
    infoBox.classList.add('hidden');
    if (!url) { errBox.textContent = 'Укажите ссылку подписки'; errBox.classList.remove('hidden'); return; }
    setBusy(btn, true);
    try {
      var d = await api('subscriptions/add', { method: 'POST', body: { name: name, url: url } });
      var sum = d.summary || {};
      var autoNote = d.auto_count ? ', авто-профилей: ' + d.auto_count : '';
      infoBox.textContent = 'Подписка «' + d.name + '» добавлена: серверов ' + ((d.servers || []).length) + autoNote + ', пропущено ссылок ' + (sum.skipped || 0) + '.';
      infoBox.classList.remove('hidden');
      toast('Подписка добавлена: ' + ((d.servers || []).length) + ' серверов', 'ok');
      $('subName').value = '';
      $('subUrl').value = '';
      await Promise.all([loadServers(), loadStatus(true)]);
      pingAll(null);
    } catch (e) {
      if (!e.unauthorized) {
        var extra = '';
        if (e.data && e.data.skipped !== undefined) extra = ' (пропущено ссылок: ' + e.data.skipped + ')';
        errBox.textContent = (e.message || 'Не удалось добавить подписку') + extra;
        errBox.classList.remove('hidden');
      }
    } finally {
      setBusy(btn, false);
    }
  }

  /* ------------------------------------------------------------ events */

  function bind() {
    $('loginForm').addEventListener('submit', onLogin);
    $('logoutBtn').addEventListener('click', onLogout);
    $('addSubForm').addEventListener('submit', onAddSub);
    $('showUrlBtn').addEventListener('click', function () {
      var inp = $('subUrl');
      var show = inp.type === 'password';
      inp.type = show ? 'text' : 'password';
      $('showUrlBtn').textContent = show ? 'Скрыть ссылку' : 'Показать ссылку';
    });

    document.addEventListener('click', function (ev) {
      var t = ev.target.closest ? ev.target.closest('[data-view],[data-goto],[data-xkeen],[data-apply],[data-probe],[data-speedtest],[data-sub-refresh],[data-sub-delete]') : null;
      if (!t) return;
      if (t.hasAttribute('data-view')) { switchView(t.getAttribute('data-view')); return; }
      if (t.hasAttribute('data-goto')) { switchView(t.getAttribute('data-goto')); return; }
      if (t.hasAttribute('data-xkeen')) { xkeenAction(t.getAttribute('data-xkeen')); return; }
      if (t.hasAttribute('data-apply')) { applyServer(t.getAttribute('data-apply'), t); return; }
      if (t.hasAttribute('data-probe')) { probeServer(t.getAttribute('data-probe'), t); return; }
      if (t.hasAttribute('data-speedtest')) { speedTestServer(t.getAttribute('data-speedtest'), t); return; }
      if (t.hasAttribute('data-sub-refresh')) { refreshSubs(t.getAttribute('data-sub-refresh'), t); return; }
      if (t.hasAttribute('data-sub-delete')) { deleteSub(t.getAttribute('data-sub-delete'), t); return; }
    });

    $('pingAllBtn').addEventListener('click', function () { pingAll(this); });
    $('refreshAllBtn').addEventListener('click', function () { refreshSubs('', this); });
    $('probeActiveBtn').addEventListener('click', function () { probeActive(this); });
    $('probeActiveBtn2').addEventListener('click', function () { probeActive(this); });
    if ($('autoEnabled')) $('autoEnabled').addEventListener('change', function () { setAutoMode(!!this.checked); });
    if ($('autoRunBtn')) $('autoRunBtn').addEventListener('click', function () { runAutoNow(); });
    if ($('subAutoEnabled')) $('subAutoEnabled').addEventListener('change', function () { setSubAutoEnabled(!!this.checked); });
    if ($('subAutoInterval')) $('subAutoInterval').addEventListener('change', function () { setSubAutoInterval(this); });
    if ($('autoApplyEnabled')) $('autoApplyEnabled').addEventListener('change', function () { setAutoApplyEnabled(!!this.checked); });
    if ($('appUpdateEnabled')) $('appUpdateEnabled').addEventListener('change', function () { setAppUpdateEnabled(!!this.checked); });
    if ($('appUpdateInterval')) $('appUpdateInterval').addEventListener('change', function () { setAppUpdateInterval(this); });
    if ($('appUpdateCheckBtn')) $('appUpdateCheckBtn').addEventListener('click', function () { checkAppUpdate(); });
    if ($('appUpdateRunBtn')) $('appUpdateRunBtn').addEventListener('click', function () { runAppUpdate(); });
    if ($('xrayUpdateCheckBtn')) $('xrayUpdateCheckBtn').addEventListener('click', function () { checkXrayUpdate(); });
    if ($('xrayUpdateRunBtn')) $('xrayUpdateRunBtn').addEventListener('click', function () { runXrayUpdate(); });
    document.addEventListener('change', function (ev) {
      var t = ev.target;
      if (t && t.hasAttribute && t.hasAttribute('data-auto-pick')) {
        setAutoPick(t.getAttribute('data-auto-pick'), !!t.checked);
      }
    });
    var us = document.getElementById('uplinkSelect');
    if (us) us.addEventListener('change', function(){
      us.setAttribute('data-dirty','1');
      if (S.status) renderUplinkSelect(S.status);
    });

    var uab = document.getElementById('saveApplyUplinkBtn');
    if (uab) uab.addEventListener('click', async function(){
      var btn = this;
      setBusy(btn, true);
      try {
        var sel = document.getElementById('uplinkSelect');
        var iface = (sel && sel.value) || '';
        var d = await api('uplink', {method:'POST', body:{iface: iface}});
        if (sel) sel.setAttribute('data-dirty','0');
        await loadStatus(true);
        var active = (S.status && S.status.active_server && S.status.active_server.id) ? S.status.active_server.id : '';
        if (!active) {
          toast('Uplink сохранён: ' + ((d && d.uplink_iface) || 'авто') + '. Активный сервер не выбран.', 'ok');
        } else {
          toast('Uplink сохранён, применяю активный сервер...', 'ok');
          await api('apply', {method:'POST', body:{id: active}});
          toast('Применено. Xray перезапущен с новым uplink.', 'ok');
          await Promise.all([loadStatus(true), loadServers()]);
        }
      } catch (e) { toast(e.message || 'Ошибка', 'err'); }
      finally { setBusy(btn, false); }
    });
    $('logsRefreshBtn').addEventListener('click', function () { loadLogs(); });
    $('logTabXray').addEventListener('click', function () { S.logTab = 'xray'; loadLogs(); });
    $('logTabPanel').addEventListener('click', function () { S.logTab = 'panel'; loadLogs(); });

    document.addEventListener('visibilitychange', function () {
      if (!document.hidden && S.authed && S.view === 'servers') loadTraffic();
    });
    window.addEventListener('resize', function () {
      if (S.view === 'servers') drawTraffic();
    });
  }

  async function init() {
    bind();
    try {
      var d = await api('session');
      if (d.authed) await showApp();
      else showLogin();
    } catch (e) {
      showLogin();
    }
  }

  init();
})();
