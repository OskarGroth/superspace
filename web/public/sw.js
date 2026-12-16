// Superspace Zero-Content Web Push Service Worker.
// Intentionally handles ONLY `push` and `notificationclick` — never intercepts fetch/SSE requests.

self.addEventListener('install', () => {
  self.skipWaiting();
});

self.addEventListener('activate', (event) => {
  event.waitUntil(self.clients.claim());
});

self.addEventListener('push', (event) => {
  let data = {};
  try {
    if (event.data) data = event.data.json();
  } catch {
    data = {};
  }

  let body = 'An agent needs your input';
  let tag = 'superspace-needs-you';
  if (data && data.test === true) {
    body = 'Push notifications are connected';
    tag = 'superspace-test';
  } else if (data && data.goal === 'attention') {
    body = 'A goal needs your attention';
    tag = 'superspace-goal';
  } else if (data && data.goal === 'finished') {
    body = 'A goal finished';
    tag = 'superspace-goal';
  } else if (data && typeof data.n === 'number' && Number.isFinite(data.n) && data.n > 1) {
    body = `${Math.floor(data.n)} agents need your input`;
  }

  event.waitUntil(
    self.registration.showNotification('Superspace', {
      body,
      tag,
      renotify: true,
      icon: '/icon-192.png',
      badge: '/icon-192.png',
    }),
  );
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((clients) => {
      for (const client of clients) {
        if ('focus' in client) {
          client.postMessage({ type: 'superspace:open-triage' });
          return client.focus();
        }
      }
      if (self.clients.openWindow) {
        return self.clients.openWindow('/');
      }
      return undefined;
    }),
  );
});
