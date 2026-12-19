'use strict'

/**
 * 模块职责：系统分享接收（`Open-With` / `sendData`）、碰一碰收件箱（`NativeShareInbox`）与跨端协同媒体写入（`NativeHarmonyShare`）安全边界回归测试套件。
 * 调用链与依赖：通过 `node:test` 运行，依赖 `./native-test-runtime.cjs` 沙箱加载 `NativeHarmonyShare`、`NativeShareInbox` 及 `NativeChat` 页面分享消费方法（`consumeIncomingShares`、`finishIncomingShare`）。
 * 核心约束：
 * 1. 外部传入的 `Want` 或分享记录必须拒绝本应用自身包名沙箱 URI 与裸绝对路径，且在用户显式点击确认附加前严禁读取任何外部附件字节。
 * 2. 仅当前进程注册的活跃碰一碰目录可放行本地媒体子文件，仅受控分配的收件箱/协同文件可被释放或过期回收，临时写入/刷盘/关闭任一阶段报错不得残留半截文件。
 */
const test=require('node:test')
const assert=require('node:assert/strict')
const {randomUUID}=require('node:crypto')
const {sandbox,context,pageMethods}=require('./native-test-runtime.cjs')

/** 构建模拟 `@kit.ShareKit`、`fileUri` 与符号链接感知 `lstat`/`rmdir` 的系统分享测试沙箱。 */
function sharing() {
  const records=[]
  const {api,fileIo,load}=sandbox({
    '@kit.ArkData':{uniformTypeDescriptor:{UniformDataType:{ZIP_ARCHIVE:'zip'}}},
    '@kit.ShareKit':{systemShare:{getSharedData:async()=>({getRecords:()=>records})},harmonyShare:{}},
    './NativeImmersiveUI':{},
  })
  const ctx={...context(),abilityInfo:{bundleName:'test.local'}}
  const share=load('./NativeHarmonyShare')
  const inbox=load('./NativeShareInbox')
  const uri='file://docs/storage/Shared/note.txt'
  const other='file://test.local/fixture.txt'
  load('@kit.CoreFileKit').fileUri={
    getUriFromPath:path=>'file://test.local'+path,
    FileUri:class{constructor(value){this.path=new URL(value).pathname}},
  }
  fileIo.lstat=async path=>({
    isDirectory:()=>fileIo.dirs.has(path),isFile:()=>fileIo.data.has(path),isSymbolicLink:()=>false,mtime:1,
  })
  fileIo.rmdir=async path=>fileIo.dirs.delete(path)
  return {api,fileIo,ctx,share,inbox,records,uri,other}
}

test('normal Open-With and share records accept external documents, reject own bundle and preserve text',async()=>{
  const {share,ctx,records,uri,other}=sharing()
  const open=value=>share.parseIncomingShareWant({action:'ohos.want.action.viewData',uri:value},ctx.abilityInfo.bundleName)
  assert.deepEqual((await open(uri)).uris,[uri])
  assert.equal(await open(other),null)
  assert.equal(await open('/private/fixture.txt'),null)
  assert.equal((await open(uri+'.zip')).archiveUri,uri+'.zip')
  records.push({uri,content:'new note'},{uri:other},{uri},{uri:other+'.zip',utd:'zip'})
  const parsed=await share.parseIncomingShareWant({action:'ohos.want.action.sendData'},ctx.abilityInfo.bundleName)
  assert.deepEqual(parsed.uris,[uri])
  assert.equal(parsed.text,'new note')
  assert.equal(parsed.archiveUri,'')
})

test('no attachment read before explicit confirmation, serial decisions, cancel discards the payload',async()=>{
  const {api,ctx,uri,other,inbox}=sharing()
  const messages=[{uris:[uri],text:'first'},{uris:[uri,other],text:'second'},{uris:[other],text:''}]
  const page=pageMethods({...api,...inbox,nextIncomingShare:()=>messages.shift(),triggerNativeHaptic(){}},
    ['appendIncomingText','consumeIncomingShares','finishIncomingShare'])
  const reads=[]
  Object.assign(page,{host:()=>ctx,loaded:true,draft:'',rememberCurrentDraft(){},scheduleDraftSave(){},
    syncContinuationState(){},acceptExternalAttachmentUris:async uris=>{reads.push([...uris])}})
  await page.consumeIncomingShares()
  await page.consumeIncomingShares()
  assert.equal(page.incomingChoice.text,'first')
  assert.deepEqual(reads,[])
  assert.equal(page.draft,'')
  await page.finishIncomingShare('cancel')
  assert.deepEqual(reads,[])
  assert.equal(page.incomingChoice.text,'second')
  await page.finishIncomingShare('attach')
  assert.deepEqual(reads,[[uri]])
  assert.equal(page.draft,'second')
  await page.finishIncomingShare('attach')
  assert.deepEqual(reads,[[uri]])
  assert.equal(page.incomingChoice,null)
})

test('only the registered receiver folder can supply local media and only owned files can be retired',async()=>{
  const {fileIo,ctx,share,inbox}=sharing()
  const dir=await inbox.newKnockInbox(ctx)
  const photo=dir+'/photo.jpg'
  const ordinary=ctx.filesDir+'/ordinary.txt'
  fileIo.data.set(ordinary,Buffer.of(42))
  assert.equal(inbox.incomingFileUri(photo,ctx.abilityInfo.bundleName), '')
  assert.ok(inbox.incomingFileUri(photo,ctx.abilityInfo.bundleName,dir))
  assert.equal(inbox.incomingFileUri(ordinary,ctx.abilityInfo.bundleName,dir),'')
  await inbox.releaseShareInbox(ordinary)
  assert.ok(fileIo.data.has(ordinary))
  const item=await share.saveCollaborationBufferToUri(ctx,'jpg',Uint8Array.of(1,2,3,4).buffer)
  assert.deepEqual(fileIo.data.get(item.path),Buffer.of(1,2,3,4))
  const stale=ctx.filesDir+'/nuwa-knock-inbox/'+randomUUID()
  fileIo.dirs.add(stale)
  fileIo.listFile=async folder=>[...fileIo.data.keys(),...fileIo.dirs].filter(f=>f.startsWith(folder+'/')).map(f=>f.slice(folder.length+1))
  await inbox.pruneShareInboxes(ctx)
  assert.equal(fileIo.dirs.has(stale),false)
  assert.ok(fileIo.data.has(item.path) && fileIo.dirs.has(dir))
  await inbox.releaseShareInbox(dir)
  await inbox.releaseShareInbox(item.path)
  assert.equal(fileIo.data.has(item.path)||fileIo.dirs.has(dir),false)
  assert.equal(inbox.incomingFileUri(photo,ctx.abilityInfo.bundleName,dir),'')
})

test('failed temporary writes and close errors leave no collaboration document',async()=>{
  for (const phase of ['write','fsync','close']) {
    const {fileIo,ctx,share}=sharing()
    fileIo[phase]=async()=>{throw new Error('disk failure')}
    await assert.rejects(share.saveCollaborationBufferToUri(ctx,'pdf',Uint8Array.of(1,2,3).buffer),/disk failure/)
    assert.equal(fileIo.data.size,0)
  }
})
