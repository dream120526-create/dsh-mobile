// Injected at document start into every page the harness serves.
// Two jobs: pin the interface language to Chinese before the locale plugin reads
// navigator, and report whether the app actually mounted plus any JS failures.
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

  send('START ' + location.href);

  document.addEventListener('DOMContentLoaded', function () {
    setTimeout(function () {
      var root = document.getElementById('root');
      send('DOM root=' + (root ? root.children.length : 'missing') +
           ' text=' + (document.body ? document.body.innerText.trim().length : 0) +
           ' sheets=' + document.styleSheets.length);
    }, 2500);
  });
})();
