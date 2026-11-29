/* Yalla Safar — Firebase Cloud Messaging service worker (v7).
 *
 * Approach: this is a CLASSIC service worker served from the app root.
 * Firebase's web SDK registers it under its own scope
 * (firebase-cloud-messaging-push-scope), so it coexists with the app's
 * PWA service worker (sw.js, root scope).
 *
 * Config is NOT hard-coded here: it importScripts the app's own
 * config.js (window.YS_CONFIG is not available in a worker, so config.js
 * is evaluated and we read the same object off `self`), then loads the
 * Firebase compat SDKs from Google's CDN — the exact pattern Firebase
 * documents for the messaging SW. If the firebase block is missing from
 * config.js, this worker simply never initializes and push stays off.
 */
self.window = self; // config.js assigns window.YS_CONFIG — alias it to the worker global
importScripts("./config.js");

(function () {
  var cfg = (self.YS_CONFIG && self.YS_CONFIG.firebase) || null;
  if (!cfg || !cfg.apiKey || !cfg.projectId) return; // push disabled — stay silent
  importScripts("https://www.gstatic.com/firebasejs/10.12.2/firebase-app-compat.js");
  importScripts("https://www.gstatic.com/firebasejs/10.12.2/firebase-messaging-compat.js");
  firebase.initializeApp(cfg);
  var messaging = firebase.messaging();
  messaging.onBackgroundMessage(function (payload) {
    var n = (payload && payload.notification) || {};
    var title = n.title || "يلا سفر";
    var options = {
      body: n.body || "",
      icon: "./icons/icon-192.png",
      badge: "./icons/icon-192.png",
      dir: "rtl",
      lang: "ar",
      data: (payload && payload.data) || {}
    };
    return self.registration.showNotification(title, options);
  });
  self.addEventListener("notificationclick", function (event) {
    event.notification.close();
    event.waitUntil(
      clients.matchAll({ type: "window", includeUncontrolled: true }).then(function (list) {
        for (var i = 0; i < list.length; i++) {
          if ("focus" in list[i]) return list[i].focus();
        }
        if (clients.openWindow) return clients.openWindow("./");
      })
    );
  });
})();
