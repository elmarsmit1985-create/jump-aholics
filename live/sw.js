// Caches only this app's own files; never caches Supabase data. Shows phone notifications.
const C='ja-live-v21';
self.addEventListener('install',e=>{e.waitUntil(caches.open(C).then(c=>c.addAll(['./','index.html','manifest.json','../icon-192.png','../icon-512.png'])));self.skipWaiting()});
self.addEventListener('activate',e=>{e.waitUntil(caches.keys().then(k=>Promise.all(k.filter(x=>x.startsWith('ja-live')&&x!==C).map(x=>caches.delete(x)))));self.clients.claim()});
self.addEventListener('fetch',e=>{const u=new URL(e.request.url);
  if(e.request.method!=='GET'||u.origin!==location.origin)return;
  e.respondWith(fetch(e.request).then(r=>{const cp=r.clone();caches.open(C).then(c=>c.put(e.request,cp));return r}).catch(()=>caches.match(e.request)))});

// a message sent by the notify function
self.addEventListener('push',e=>{
  let d={};try{d=e.data?e.data.json():{}}catch(x){d={title:'Jump-Aholics',body:e.data?e.data.text():''}}
  e.waitUntil(self.registration.showNotification(d.title||'Jump-Aholics',{
    body:d.body||'',tag:d.tag,icon:'../icon-192.png',badge:'../icon-192.png',data:{url:d.url||self.registration.scope}}));
});
// tapping the notification opens (or focuses) the app
self.addEventListener('notificationclick',e=>{
  e.notification.close();const url=(e.notification.data&&e.notification.data.url)||self.registration.scope;
  e.waitUntil(clients.matchAll({type:'window',includeUncontrolled:true}).then(ws=>{
    for(const w of ws){if(w.url.startsWith(self.registration.scope)&&'focus' in w)return w.focus()}
    return clients.openWindow(url)}));
});
