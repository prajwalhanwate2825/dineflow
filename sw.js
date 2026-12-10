const CACHE_NAME='dineflow-pwa-v3';
const APP_SHELL=[
  './',
  './index.html',
  './order.html',
  './review.html',
  './manifest.webmanifest',
  './icons/dineflow.svg'
];

self.addEventListener('install',event=>{
  event.waitUntil(
    caches.open(CACHE_NAME)
      .then(cache=>cache.addAll(APP_SHELL))
      .then(()=>undefined)
  );
});

self.addEventListener('message',event=>{\n  if(event.data&&event.data.type==='SKIP_WAITING') self.skipWaiting();\n});\n\nself.addEventListener('activate',event=>{
  event.waitUntil(
    caches.keys()
      .then(keys=>Promise.all(
        keys.filter(key=>key.startsWith('dineflow-pwa-')&&key!==CACHE_NAME)
          .map(key=>caches.delete(key))
      ))
      .then(()=>self.clients.claim())
  );
});

self.addEventListener('fetch',event=>{
  const req=event.request;
  if(req.method!=='GET') return;

  const url=new URL(req.url);
  if(url.origin!==self.location.origin) return;

  if(req.mode==='navigate'){
    event.respondWith((async()=>{
      try{
        const response=await fetch(req,{cache:'no-cache'});
        if(response&&response.ok){
          const cache=await caches.open(CACHE_NAME);
          await cache.put(req,response.clone());
        }
        return response;
      }catch(error){
        return await caches.match(req)
          || await caches.match('./index.html')
          || new Response('DineFlow is offline. Connect to the internet and try again.',{
            status:503,
            headers:{'Content-Type':'text/plain; charset=utf-8'}
          });
      }
    })());
    return;
  }

  event.respondWith((async()=>{
    const cached=await caches.match(req);
    const network=fetch(req,{cache:'no-cache'}).then(async response=>{
      if(response&&response.ok){
        const cache=await caches.open(CACHE_NAME);
        await cache.put(req,response.clone());
      }
      return response;
    });
    if(cached){
      event.waitUntil(network.then(()=>undefined).catch(()=>undefined));
      return cached;
    }
    try{return await network;}
    catch(error){
      return new Response('This file is unavailable offline.',{
        status:503,
        headers:{'Content-Type':'text/plain; charset=utf-8'}
      });
    }
  })());
});
