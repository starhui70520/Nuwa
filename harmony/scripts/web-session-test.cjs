'use strict'

/**
 * 模块职责：DeepSeek WebView 持久/无痕会话双路清理（AND-14）、旧版历史迁移同源 HTTPS 下载门控（HMY-16）及本地回环 OAuth 授权回调服务器（HMY-17）回归测试套件。
 * 调用链与依赖：通过 `node:test` 执行，依赖 `./native-test-runtime.cjs` 沙箱加载 `NativeDeepSeekWebSession`、`NativeOAuthLoopbackServer` 与 `NativeChat.handleAuthorizationCallback`。
 * 核心约束：
 * 1. WebView 登出清理必须在不读取任何 Cookie 明文的前提下独立清除常规 Cookie、隐私模式 Cookie 及 `platform.deepseek.com` / `chat.deepseek.com` 源站 WebStorage。
 * 2. 迁移下载仅放行来自 `https://chat.deepseek.com/` 同源 HTTPS 或同源 `blob:` URL；本地 OAuth 回环服务必须区分用户批准与拒绝（`access_denied`），且须等待 HTTP 响应报文完整写出后才关闭客户端套接字与监听端口。
 */
const test=require('node:test')
const assert=require('node:assert/strict')
const {sandbox,pageMethods,gate,buffer}=require('./native-test-runtime.cjs')
const {setImmediate:next}=require('node:timers/promises')

/** 构造记录所有 `@kit.ArkWeb` Cookie 与 WebStorage 清理调用并支持单阶段故障注入的测试环境。 */
function webEnvironment(calls,fail) {
  const record=(name,...args)=>{
    calls.push([name,...args])
    if(name===fail)throw new Error('not available')
  }
  const kit={
    WebCookieManager:{clearAllCookies:async()=>record('persistent'),saveCookieAsync:async()=>record('flush'),
      clearAllCookiesSync:privateMode=>record('private',privateMode)},
    WebStorage:{deleteOrigin:origin=>record('origin',origin),deleteAllData:privateMode=>record('storage',privateMode)}
  }
  return sandbox({'@kit.ArkWeb':{webview:kit}}).load('./NativeDeepSeekWebSession')
}

test('AND-14 app persistent and incognito WebView data clear independently, without reading any cookies',async()=>{
  for(const phase of [undefined,'persistent','origin','private']){
    const calls=[]
    const session=webEnvironment(calls,phase)
    assert.equal(await session.clearDeepSeekWebSession(),!phase)
    assert.ok(calls.some(row=>row[0]==='persistent'))
    assert.ok(calls.some(row=>row[0]==='private'&&row[1]===true))
    assert.deepEqual(calls.filter(row=>row[0]==='origin').map(row=>row[1]),[
      'https://platform.deepseek.com','https://chat.deepseek.com'])
  }
})

test('HMY-16 only HTTPS provider pages and same-site authenticated downloads may enter migration',()=>{
  const {nativeMigrationDownloadAllowed:approve,nativeMigrationPage:page}=webEnvironment([])
  const source='https://chat.deepseek.com/'
  const zip=source+'fixture.zip'
  assert.equal(page(source),true)
  assert.equal(approve(source,zip,zip),true)
  assert.equal(approve(source,zip,'blob:'+source+'fixture'),true)
  assert.equal(approve(source,'https://example.invalid/notes.zip',zip),false)
  assert.equal(approve(source,zip,'https://example.invalid/notes.zip'),false)
  assert.equal(approve('https://example.invalid/',zip,zip),false)
  assert.equal(approve(source,zip,'http://chat.deepseek.com/fixture.zip'),false)
  assert.equal(page('https://platform.deepseek.com/'),false)
})

test('HMY-17 denial and approval are distinguished and callback shutdown waits for the response',async()=>{
  for (const outcome of ['received','declined','invalid']) {
    const send=gate()
    const events={}
    const connectionEvents={}
    const close=[]
    const reply=[]
    const listener={listen:async()=>{},getLocalAddress:async()=>({address:'127.0.0.1',port:12345}),
      on:(name,action)=>{events[name]=action},close:async()=>close.push('server')}
    const socket={constructTCPSocketServerInstance:()=>listener}
    const {load,api}=sandbox({'@kit.NetworkKit':{socket,http:{}}})
    const {NativeOAuthLoopbackServer}=load('./NativeOAuthLoopbackServer')
    const server=new NativeOAuthLoopbackServer()
    const page=pageMethods(api,['handleAuthorizationCallback'])
    const consumed=[]
    Object.assign(page,{authorizing:true,authAttempt:1,accountController:{
      canHandleRedirect:()=>outcome!=='invalid',isDeclinedRedirect:()=>outcome==='declined'},
      async consumeAuthorization(){consumed.push(true);await Promise.resolve();server.stop()}})
    await server.start(value=>page.handleAuthorizationCallback(value,1))
    const connection={clientId:1,on:(name,action)=>{connectionEvents[name]=action},
      send:async({data})=>{reply.push(data);return send.promise},close:async()=>close.push('connection')}
    events.connect(connection)
    const query=outcome==='declined'?'error=access_denied':'code=sample'
    connectionEvents.message({message:buffer('GET /oauth/callback?'+query+' HTTP/1.1\r\nHost: 127.0.0.1:12345\r\n\r\n'),
      remoteInfo:{address:'127.0.0.1'}})
    await next()
    assert.equal(consumed.length,outcome==='invalid'?0:1)
    assert.deepEqual(close,[])
    assert.equal(reply.length,1)
    const [header,body]=reply[0].split('\r\n\r\n')
    assert.equal(Number(/Content-Length: (\d+)/.exec(header)[1]),Buffer.byteLength(body))
    assert.equal(header.startsWith('HTTP/1.1 200'),outcome==='received')
    assert.equal(body.includes('Authorization canceled'),outcome==='declined')
    send.resolve()
    await next()
    server.stop()
    assert.deepEqual(close,['connection','server'])
  }
})
