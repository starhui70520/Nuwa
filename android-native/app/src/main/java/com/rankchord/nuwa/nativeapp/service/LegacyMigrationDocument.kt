package com.rankchord.nuwa.nativeapp.service

/**
 * 模块职责：零网络纯内存注入的旧版 Capacitor/WebView 同源（`https://localhost` / `http://localhost`）`localStorage` 与 `IndexedDB` 提取脚本 HTML 生成器。
 * 调用链与依赖：由 [LegacyMigrationPage] 通过 `loadDataWithBaseURL` 直接注入隔离 `WebView`；与 [LegacyMigrationChannel] 共享分片尺寸与容量上限常量。
 * 核心约束与容错边界：
 * 1. 强 CSP 与一次性 Nonce 端口绑定：内联 `Content-Security-Policy` 设为 `default-src 'none'; script-src 'nonce-<32hex>'`，脚本仅接受顶层窗口、精确同源、匹配 128-bit 随机 Nonce 且附带唯一 `MessagePort` 的首条握手消息，随即注销全局监听器，杜绝任何外部脚本注入或端口劫持。
 * 2. 只读无污染探测：`openExistingDb('chat-demo')` 一旦触发 `onupgradeneeded`（说明该源下原本不存在旧库）立即 `transaction.abort()`，绝不在空白沙盒中创建空库垃圾。
 * 3. 短事务分页防游标超时：按 128 键一批使用 `IDBKeyRange.lowerBound(last, true)` 开启短生命周期只读事务扫描 `files`（按 384 KiB Base64 分片带背压传输）与 `sessions`（超 40 万字符自动分片），单条损坏记录独立上报 `failed` 不阻断其余数据抢救。
 */
internal object LegacyMigrationDocument {
    private const val PATH = "/__nuwa_legacy_migrate__.html"

    /** 校验仅允许 `https://localhost` 或 `http://localhost` 两个历史 Capacitor 本地源并返回合成基址 URL。 */
    fun target(origin: String): String {
        require(origin == "https://localhost" || origin == "http://localhost")
        return origin + PATH
    }

    /** 生成嵌入指定同源校验 [origin] 与一次性 32 位十六进制安全令牌 [nonce] 的完整迁移提取 HTML 文档。 */
    fun html(origin: String, nonce: String): String {
        target(origin)
        require(nonce.matches(Regex("[0-9a-f]{32}")))
        return """
        <!doctype html>
        <html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'nonce-$nonce'; base-uri 'none'; form-action 'none'; frame-src 'none'">
        </head><body><script nonce="$nonce">
        window.addEventListener('message', async function receive(event) {
          if (window.top!==window || location.origin!=='$origin' ||
              event.data!=='$nonce' || !event.ports || event.ports.length!==1) return;
          window.removeEventListener('message',receive);
          const port=event.ports[0];
          const CHUNK_BYTES=${LegacyMigrationChannel.FILE_SLICE_BYTES};
          const SESSION_CHUNK_CHARS=${LegacyMigrationChannel.SESSION_SLICE_CHARS};
          const MAX_SESSION_CHARS=${LegacyMigrationChannel.MAX_SESSION_CHARS};
          const MAX_FILE_BYTES=${LegacyMigrationChannel.MAX_FILE_BYTES};
          const MAX_MESSAGE_CHARS=${LegacyMigrationChannel.MAX_MESSAGE_CHARS};

          function send(...fields) {
            return new Promise((resolve,reject)=>{
              const text=JSON.stringify(fields);
              if (text.length>MAX_MESSAGE_CHARS) { reject(new Error('Record too large')); return; }
              port.onmessage=function(message) {
                port.onmessage=null;
                resolve(message.data==='1');
              };
              port.postMessage(text);
            });
          }

          function uint8ToBase64(bytes) {
            let bin = '';
            const step = 8192;
            for (let i = 0; i < bytes.length; i += step) {
              const sub = bytes.subarray(i, Math.min(i + step, bytes.length));
              bin += String.fromCharCode.apply(null, sub);
            }
            return btoa(bin);
          }

          function reqToPromise(req) {
            return new Promise((resolve, reject) => {
              req.onsuccess = () => resolve(req.result);
              req.onerror = () => reject(req.error || new Error('IDB request failed'));
            });
          }

          function openExistingDb(name) {
            return new Promise((resolve, reject) => {
              let createdFresh = false;
              const req = indexedDB.open(name);
              req.onupgradeneeded = () => {
                // DB did not exist on this origin; abort creation so we don't pollute empty storage!
                createdFresh = true;
                try { req.transaction.abort(); } catch (_) {}
              };
              req.onsuccess = () => {
                const db = req.result;
                if (createdFresh) {
                  try { db.close(); } catch (_) {}
                  resolve(null);
                } else {
                  resolve(db);
                }
              };
              req.onerror = () => {
                if (createdFresh) resolve(null);
                else reject(req.error || new Error('openDB failed'));
              };
            });
          }

          function count(db,name) {
            return reqToPromise(db.transaction(name,'readonly').objectStore(name).count());
          }

          function nextKeys(store,range) {
            if (typeof store.getAllKeys==='function') return reqToPromise(store.getAllKeys(range,128));
            return new Promise((resolve,reject)=>{
              const keys=[];
              const query=store.openKeyCursor(range);
              query.onerror=()=>reject(new Error('Key scan failed'));
              query.onsuccess=()=>{
                const cursor=query.result;
                if (!cursor) { resolve(keys); return; }
                keys.push(cursor.key);
                if (keys.length===128) resolve(keys);
                else cursor.continue();
              };
            });
          }

          function readSlice(slice) {
            if (typeof slice.arrayBuffer==='function') return slice.arrayBuffer();
            return new Promise((resolve,reject)=>{
              const reader=new FileReader();
              reader.onload=()=>resolve(reader.result);
              reader.onerror=reader.onabort=()=>reject(new Error('File read failed'));
              reader.readAsArrayBuffer(slice);
            });
          }

          // Keep readonly transactions short. A failed cursor must not mark a partial scan as complete.
          async function scan(db,name,expected,process) {
            let last,visited=0;
            while (visited<expected) {
              const store=db.transaction(name,'readonly').objectStore(name);
              const range=visited ? IDBKeyRange.lowerBound(last,true) : undefined;
              const keys=await nextKeys(store,range);
              if (!keys.length) throw new Error('Incomplete key scan');
              for (const key of keys) {
                last=key;
                await process(key);
                visited++;
              }
            }
            if (visited!==expected) throw new Error('Record count changed');
          }

          function getOne(db,name,key) {
            return reqToPromise(db.transaction(name,'readonly').objectStore(name).get(key));
          }

          try {
            const values={};
            for (let i=0;i<localStorage.length;i++) {
              const key=localStorage.key(i);
              if (key && key.startsWith('chat-demo:')) {
                const value=localStorage.getItem(key);
                if (value!==null) values[key]=value;
              }
            }
            await send('settings',JSON.stringify(values));
            const db=await openExistingDb('chat-demo');
            if (db) {
              try {
                const files=db.objectStoreNames.contains('files') ? await count(db,'files') : 0;
                const sessions=db.objectStoreNames.contains('sessions') ? await count(db,'sessions') : 0;
                await send('counts',files,sessions);
                await scan(db,'files',files,async function(rawKey) {
                  const key=String(rawKey);
                  if (await send('known',key)) return;
                  try {
                    const record=await getOne(db,'files',rawKey);
                    const blob=record && record.blob;
                    if (!blob || typeof blob.slice!=='function' || !blob.size || blob.size>MAX_FILE_BYTES) {
                      throw new Error('Invalid legacy attachment');
                    }
                    let accepted=await send('file',key,blob.type||'',blob.size);
                    for (let off=0;accepted && off<blob.size;off+=CHUNK_BYTES) {
                      const slice=blob.slice(off,Math.min(off+CHUNK_BYTES,blob.size));
                      const buf=await readSlice(slice);
                      accepted=await send('bytes',key,uint8ToBase64(new Uint8Array(buf)));
                    }
                    await send('finishFile',key);
                  } catch (_) { await send('failed','file',key); }
                });
                await scan(db,'sessions',sessions,async function(rawKey) {
                  const key=String(rawKey);
                  if (!(await send('wanted',key))) return;
                  try {
                    const value=await getOne(db,'sessions',rawKey);
                    const json=JSON.stringify(value);
                    if (!json || json.length>MAX_SESSION_CHARS) throw new Error('Invalid legacy session');
                    if (json.length<=SESSION_CHUNK_CHARS) {
                      await send('session',key,json);
                    } else {
                      await send('beginSession',key,json.length);
                      for (let off=0;off<json.length;off+=SESSION_CHUNK_CHARS) {
                        await send('text',key,json.slice(off,off+SESSION_CHUNK_CHARS));
                      }
                      await send('finishSession',key);
                    }
                  } catch (_) { await send('failed','session',key); }
                });
              } finally { db.close(); }
            }
            port.postMessage('["done"]');
          } catch (_) {
            port.postMessage('["error"]');
          }
        });
        </script></body></html>
        """.trimIndent()
    }
}
