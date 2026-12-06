self.addEventListener("push", (event) => {
  let data = {};
  try { data = event.data ? event.data.json() : {}; } catch (_) {}
  const title = data.title || "SVEE Online";
  const options = {
    body: data.body || "Há uma actualização na plataforma de exames.",
    icon: "./icon-192.png",
    badge: "./icon-192.png",
    tag: data.tag || "svee-notification",
    renotify: true,
    data: { url: data.url || "https://minerioinaciomendes-collab.github.io/SVEE-ONLINE/" }
  };
  event.waitUntil(self.registration.showNotification(title, options));
});

self.addEventListener("notificationclick", (event) => {
  event.notification.close();
  const target = event.notification.data && event.notification.data.url
    ? event.notification.data.url
    : "https://minerioinaciomendes-collab.github.io/SVEE-ONLINE/";
  event.waitUntil((async () => {
    const windows = await clients.matchAll({ type: "window", includeUncontrolled: true });
    for (const client of windows) {
      if ("focus" in client) {
        await client.focus();
        if ("navigate" in client) await client.navigate(target);
        return;
      }
    }
    if (clients.openWindow) await clients.openWindow(target);
  })());
});