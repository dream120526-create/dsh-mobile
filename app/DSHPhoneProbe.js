// Injected at document start into every page the harness serves.
// Jobs: pin the interface language to Chinese before the locale plugin reads
// navigator, report whether the app mounted, and — the part that mattered — say
// exactly why an /api request fails. "Load failed" from the UI is a bare fetch
// rejection, so the probe re-runs one and reports the status or the error name.
(function () {
  try {
    Object.defineProperty(navigator, 'languages', { configurable: true, get: function () { return ['zh-CN', 'zh']; } });
    Object.defineProperty(navigator, 'language', { configurable: true, get: function () { return 'zh-CN'; } });
  } catch (e) {}

  function send(m) {
    try { window.webkit.messageHandlers.dshDiag.postMessage(String(m).slice(0, 400)); } catch (e) {}
  }

  window.addEventListener('error', function (e) {
    send('JSERROR ' + (e.message || '') + ' @ ' + String(e.filename || '').split('/').pop() + ':' + (e.lineno || 0));
  }, true);

  window.addEventListener('unhandledrejection', function (e) {
    var r = e.reason;
    send('JSREJECT ' + (r && r.message ? r.message : r));
  });

  // Never include location.search: the launch token lives there and this line
  // ends up in the diagnostics file the share sheet can export.
  send('START ' + location.origin + location.pathname);

  document.addEventListener('DOMContentLoaded', function () {
    setTimeout(function () {
      var root = document.getElementById('root');
      send('DOM root=' + (root ? root.children.length : 'missing') +
           ' text=' + (document.body ? document.body.innerText.trim().length : 0) +
           ' sheets=' + document.styleSheets.length +
           ' cookie=' + (document.cookie ? document.cookie.length : 0));
    }, 2500);

    // Same-origin fetch, exactly what the settings panels do.
    setTimeout(function () {
      fetch(location.origin + '/', { credentials: 'include', cache: 'no-store' })
        .then(function (r) { send('FETCH root -> ' + r.status); })
        .catch(function (e) { send('FETCHERR root -> ' + (e && (e.name + ':' + e.message))); });
      fetch(location.origin + '/api/llm/listProviders', {
        credentials: 'include', cache: 'no-store',
        headers: { 'content-type': 'application/json' },
        method: 'POST', body: '{}',
      })
        .then(function (r) { send('FETCH api -> ' + r.status); })
        .catch(function (e) { send('FETCHERR api -> ' + (e && (e.name + ':' + e.message))); });
    }, 4000);
  });
})();
