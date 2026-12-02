// عامل خدمة بسيط: يجلب أحدث نسخة من الإنترنت دائماً، ويستخدم النسخة المحفوظة فقط عند انقطاع الاتصال.
const CACHE = 'mq-v1';
self.addEventListener('install', e => self.skipWaiting());
self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));
self.addEventListener('fetch', e => {
  const req = e.request;
  if (req.method !== 'GET' || new URL(req.url).origin !== self.location.origin) return; // لا نتدخل في اتصالات قاعدة البيانات
  e.respondWith(
    fetch(req).then(res => { const copy = res.clone(); caches.open(CACHE).then(c => c.put(req, copy)).catch(() => {}); return res; })
      .catch(() => caches.match(req, { ignoreSearch: true }))
  );
});
