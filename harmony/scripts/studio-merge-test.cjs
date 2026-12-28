'use strict'

/**
 * 模块职责：创作工作室（Character Studio）单项目增量导入冲突重映射、跨项目角色世界书可见性过滤、本地头像三态引用回收及项目/角色编辑抽屉并发状态归并测试套件。
 * 调用链与依赖：通过 `node:test` 运行，依赖 `./native-test-runtime.cjs` 沙箱测试 `NativeCharacterStudio`、`NativeCharacterStudioStorage`、`NativeStudioProjectImport`、`NativeStudioAvatarFiles` 及 `NativeCharacterStudioSheets` 组件方法。
 * 核心约束：
 * 1. 单项目包导入必须保持幂等增量：ID 冲突但内容不同的角色与专属世界书自动重映射且不改动本地原角色或其他项目；纯世界书导入保留本地头像。
 * 2. 头像文件仅在快照重命名与目录 `fsync` 均确认完成、且所有角色卡与历史调用记录（`invocations`）均不再引用该托管文件时才物理删除，外部非托管路径永不误删。
 */
const test=require('node:test')
const assert=require('node:assert/strict')
const {sandbox,context,componentMethods,gate}=require('./native-test-runtime.cjs')
const card=(id,name=id)=>({id,name,aliases:[],avatarPreset:'ink_sword',personality:'',persona:name,
  openingGreeting:'',memories:[],createdAt:100,updatedAt:110})
const group=(id,characterIds)=>({id,name:id,description:id+' description',characterIds,createdAt:10,updatedAt:20})
const lore=(id,groupId,content,overrides={})=>({id,groupId,title:id,content,category:'设定',keywords:[],
  activationMode:'always',visibilityScope:'all',allowedCharacterIds:[],priority:50,enabled:true,
  createdAt:10,updatedAt:20,...overrides})

test('project import is additive, remaps collisions, and replays without changing the cast or other projects',()=>{
  const {api}=sandbox()
  const local=api.createEmptyStudioSnapshot()
  const original={...card('a','local'),avatarUri:'local.png'}
  local.characters=[original,card('b')]
  local.creationGroups=[group('target',['a','b']),group('other',['a'])]
  local.worldbookEntries=[lore('same','other','keep private')]
  const external=card('a','incoming')
  external.memories=[{id:'m',characterId:'a',content:'incoming memory',keywords:[],category:'关系',slotKey:'',
    isPinned:true,createdAt:10,updatedAt:20}]
  const raw=api.exportProjectPackageJson(group('alien',['a','c']),[external,card('c')],[
    lore('same','alien','for imported actor',{visibilityScope:'specific',allowedCharacterIds:['a']})])
  const restore=snapshot=>api.importStudioPayloadIntoSnapshot(snapshot,api.importProjectOrWorldbookJson(raw,'target'),'target')
  const result=restore(local)
  const target=result.creationGroups.find(g=>g.id==='target')
  const added=result.characters.find(c=>c.name==='incoming')
  assert.equal(target.name,'target')
  assert.equal(target.description,'target description')
  assert.equal(target.createdAt,10)
  assert.equal(result.characters.find(c=>c.id==='a'),original)
  assert.notEqual(added.id,'a')
  assert.equal(added.memories[0].characterId,added.id)
  assert.deepEqual(target.characterIds,['a','b',added.id,'c'])
  assert.deepEqual(result.worldbookEntries.find(w=>w.groupId==='target').allowedCharacterIds,[added.id])
  assert.equal(result.worldbookEntries.find(w=>w.id==='same').content,'keep private')
  assert.deepEqual(restore(result),result)
  assert.deepEqual(local.creationGroups[0].characterIds,['a','b'])
})

test('pure lore imports and restores without avatar bytes keep the target and its local avatar',()=>{
  const {api}=sandbox()
  const local=api.createEmptyStudioSnapshot()
  local.characters=[{...card('a'),avatarUri:'local.png'}]
  local.creationGroups=[group('target',['a'])]
  const raw=api.exportProjectPackageJson(group('foreign',[]),[],[lore('x','foreign','extra')])
  const result=api.importStudioPayloadIntoSnapshot(local,api.importProjectOrWorldbookJson(raw,'target'),'target')
  assert.deepEqual(result.creationGroups,local.creationGroups)
  const backup=api.importProjectOrWorldbookJson(api.exportAllStudioDataJson(local,[],[]))
  assert.equal(api.importStudioPayloadIntoSnapshot(result,backup).characters[0].avatarUri,'local.png')
})

test('single character retrieval includes every joined project and no director, manual, disabled, or foreign entries',()=>{
  const {api}=sandbox()
  const state=api.createEmptyStudioSnapshot()
  const actor=card('actor')
  state.characters=[actor]
  state.creationGroups=[group('first',['actor']),group('second',['actor']),group('foreign',['other'])]
  state.worldbookEntries=[...Array.from({length:100},(_,i)=>lore('outsider'+i,'foreign','confidential')),
    lore('entry1','first','A'),lore('entry2','second','B',{visibilityScope:'specific',allowedCharacterIds:['actor']}),
    lore('secret','second','private',{visibilityScope:'director'}),lore('manual','first','private',{activationMode:'manual'}),
    lore('other','first','private',{visibilityScope:'specific',allowedCharacterIds:['other']}),
    lore('off','second','private',{enabled:false})]
  const entries=api.characterChatLore(state,actor.id)
  assert.deepEqual(entries.map(e=>e.id),['entry1','entry2'])
  const result=api.retrieveLocalKnowledge('private','',entries,actor,2400)
  assert.deepEqual(result.pinnedLore.map(e=>e.id),['entry1','entry2'])
  assert.doesNotMatch(JSON.stringify(result),/private|confidential/)
})

test('avatar retirement is post-publication, reference aware and confined to storage-generated files',async()=>{
  const {api,fileIo}=sandbox()
  const ctx=context()
  const store=new api.NativeCharacterStudioStorage()
  const state=await store.load(ctx)
  const avatar=await store.saveAvatarBytes(ctx,Uint8Array.of(1,2,3))
  const external=ctx.filesDir+'/outside/other.png'
  fileIo.data.set(external,Buffer.of(7))
  state.characters=[{...card('a'),avatarUri:avatar},{...card('b'),avatarUri:avatar},{...card('c'),avatarUri:external}]
  await store.save(ctx,state)
  const edited=api.deleteCharacterInSnapshot(state,'a')
  await store.save(ctx,edited)
  assert.ok(fileIo.data.has(avatar))
  const final={...edited,characters:[]}
  const rename=fileIo.renameSync
  fileIo.renameSync=()=>{throw new Error('disk full')}
  await assert.rejects(store.save(ctx,final),/disk full/)
  assert.ok(fileIo.data.has(avatar))
  fileIo.renameSync=rename
  await store.save(ctx,final)
  assert.equal(fileIo.data.has(avatar),false)
  assert.equal(fileIo.data.has(external),true)
})

test('importing a new card after saving another does not inherit its ID, memory, or avatar',async()=>{
  const {api}=sandbox()
  const editor=componentMethods({...api,splitCommaKeywords:()=>[]},'NativeCharacterStudioSheets','NativeCharacterStudioSheet',
    ['beginCreate','beginEdit','resetEditor','setDraftAvatar','resetMemoryDraft','editingCard','applyImportedDraft','commitSave'])
  const a={...card('a'),avatarUri:'local.png'}
  const cards=[]
  Object.assign(editor,{editorGeneration:0,avatarGeneration:0,snapshot:{characters:[a]},onSaveCharacter:async card=>{cards.push(card);return true}})
  editor.beginEdit(a)
  await editor.commitSave()
  await editor.applyImportedDraft({name:'B',persona:'B',aliases:[],openingGreeting:'',embeddedWorldbook:[],worldbookName:''})
  await editor.commitSave()
  assert.notEqual(cards[1].id,a.id)
  assert.equal(cards[1].avatarUri,undefined)
  assert.equal(editor.editingId,'')
  assert.equal(editor.avatarUri,'')
})

test('project snapshot changes and queued saves both preserve imported actors and unsaved edits',async()=>{
  const {api,load}=sandbox()
  const {reconcileStudioProject}=load('./NativeStudioProjectImport')
  const sheet=componentMethods({...api,reconcileStudioProject},'NativeCharacterStudioSheets','NativeCreationProjectSheet',
    ['aboutToAppear','syncProjectSnapshot','existingGroup','toggleGroupCharacter','commitSaveGroup'])
  const base=group('target',['a','b'])
  const latest={...base,name:'new name',characterIds:['a','b','c']}
  let submitted
  Object.assign(sheet,{snapshot:{creationGroups:[base]},groupId:'target',
    onSaveGroup:async (draft,baseline)=>{submitted=reconcileStudioProject(draft,baseline,latest);return true}})
  sheet.aboutToAppear()
  sheet.descInput='unsaved local edit'
  sheet.toggleGroupCharacter('b')
  sheet.toggleGroupCharacter('d')
  await sheet.commitSaveGroup(false)
  assert.deepEqual(submitted.characterIds,['a','c','d'])
  assert.equal(submitted.description,'unsaved local edit')
  sheet.snapshot={creationGroups:[latest]}
  sheet.syncProjectSnapshot()
  assert.equal(sheet.nameInput,'new name')
  assert.deepEqual(sheet.selectedCharIds,['a','c','d'])
  assert.equal(sheet.descInput,'unsaved local edit')
  await sheet.commitSaveGroup(false)
  assert.deepEqual(submitted.characterIds,['a','c','d'])
})

test('old picker completion after navigating away only discards its own staged file',async()=>{
  const {api}=sandbox()
  const editor=componentMethods(api,'NativeCharacterStudioSheets','NativeCharacterStudioSheet',
    ['beginCreate','beginEdit','resetEditor','setDraftAvatar','resetMemoryDraft','applyImportedDraft','aboutToDisappear'])
  const done=gate()
  const discarded=[]
  Object.assign(editor,{editorGeneration:0,avatarGeneration:0,onSaveAvatarBytes:async()=>done.promise,
    onDiscardAvatar:path=>discarded.push(path)})
  const applying=editor.applyImportedDraft({name:'A',persona:'A',aliases:[],openingGreeting:'',
    embeddedWorldbook:[],worldbookName:'',avatarExt:'png',avatarImageBytes:Uint8Array.of(1)})
  editor.aboutToDisappear()
  editor.beginEdit({...card('b'),avatarUri:'local.png'})
  done.resolve('staged.png')
  await applying
  assert.equal(editor.avatarUri,'local.png')
  assert.equal(editor.editingId,'b')
  assert.deepEqual(discarded,['staged.png'])
})

test('directory sync loss keeps both generations and orphan cleanup waits for a confirmed snapshot',async()=>{
  const {api,fileIo}=sandbox()
  const ctx=context()
  const store=new api.NativeCharacterStudioStorage()
  const state=await store.load(ctx)
  const old=await store.saveAvatarBytes(ctx,Uint8Array.of(1,2,3))
  const next=await store.saveAvatarBytes(ctx,Uint8Array.of(4,5,6))
  state.characters=[{...card('a'),avatarUri:old}]
  await store.save(ctx,state)
  const replacement={...state,characters:[{...card('a'),avatarUri:next}]}
  const sync=fileIo.fsync
  fileIo.fsync=async()=>{throw new Error('sync interrupted')}
  await store.save(ctx,replacement)
  assert.equal(store.pendingSync,true)
  assert.ok(fileIo.data.has(old)&&fileIo.data.has(next))
  fileIo.fsync=sync
  await store.save(ctx,replacement)
  assert.equal(store.pendingSync,false)
  assert.equal(fileIo.data.has(old),false)
  const orphan=await store.saveAvatarBytes(ctx,Uint8Array.of(7,8))
  const stat=fileIo.stat
  fileIo.stat=async path=>({...await stat(path),mtime:1})
  const reopened=await new api.NativeCharacterStudioStorage().load(ctx)
  assert.equal(reopened.characters[0].avatarUri,next)
  assert.ok(fileIo.data.has(next))
  assert.equal(fileIo.data.has(orphan),false)
})

test('an invocation keeps a historical avatar alive until its last reference is gone',async()=>{
  const {api,fileIo}=sandbox()
  const ctx=context()
  const store=new api.NativeCharacterStudioStorage()
  const state=await store.load(ctx)
  const old=await store.saveAvatarBytes(ctx,Uint8Array.of(1))
  state.invocations=[{id:'record',sessionId:'story',avatarUri:old}]
  await store.save(ctx,state)
  await store.discardAvatar(ctx,old)
  assert.ok(fileIo.data.has(old))
  await store.save(ctx,{...state,invocations:[]})
  assert.equal(fileIo.data.has(old),false)
})

test('0.6.0 project create validates a name, suppresses duplicate submissions, opens lore and starts one session',async()=>{
  const {api}=sandbox()
  const sheet=componentMethods(api,'NativeCharacterStudioSheets','NativeCreationProjectSheet',
    ['aboutToAppear','existingGroup','commitSaveGroup','submitProject','label'])
  const created=[]
  const started=[]
  const notices=[]
  let accept
  let closed=0
  Object.assign(sheet,{snapshot:{creationGroups:[]},groupId:'',activeTab:0,locale:'zh-CN',
    onSaveGroup:async group=>{
      created.push(group)
      await new Promise(resolve=>{accept=resolve})
      sheet.snapshot={creationGroups:[group]}
      return true
    },
    onToast:text=>notices.push(text),
    onStartCreationSession:async group=>{started.push(group);return true},
    onClose:()=>{closed++}})
  sheet.aboutToAppear()
  sheet.nameInput='   '
  await sheet.submitProject()
  assert.equal(created.length,0)
  assert.match(notices.pop(),/项目名称/)
  sheet.nameInput='  城门  '
  sheet.selectedCharIds=['actor']
  const saving=sheet.submitProject()
  await sheet.submitProject()
  assert.equal(created.length,1)
  assert.equal(sheet.activeTab,0)
  accept()
  await saving
  assert.equal(sheet.activeTab,1)
  assert.equal(created[0].name,'城门')
  assert.deepEqual(created[0].characterIds,['actor'])
  assert.equal(closed,0)
  await Promise.all([sheet.submitProject(),sheet.submitProject()])
  assert.deepEqual(started,created)
  assert.equal(closed,1)
})

test('0.6.0 character search covers greetings and memory keywords; saving waits for pending portrait work',async()=>{
  const {api}=sandbox()
  const editor=componentMethods({...api,splitCommaKeywords:()=>[]},'NativeCharacterStudioSheets','NativeCharacterStudioSheet',
    ['filteredCharacters','beginEdit','resetEditor','resetMemoryDraft','editingCard','commitSave'])
  const target={...card('a'),openingGreeting:'北门见',memories:[{content:'观星',keywords:['Polaris']}]}
  let closed=0,saved=0
  Object.assign(editor,{editorGeneration:0,avatarGeneration:0,snapshot:{characters:[target,card('b')]},
    initialCharacterId:'a',onClose:()=>{closed++},onSaveCharacter:async()=>{saved++;return true}})
  for(const search of ['北门','观星','POLARIS']){
    editor.searchQuery=search
    assert.deepEqual(editor.filteredCharacters(),[target])
  }
  editor.beginEdit(target)
  editor.avatarPending=true
  await editor.commitSave()
  assert.deepEqual([saved,closed],[0,0])
  editor.avatarPending=false
  await editor.commitSave()
  assert.deepEqual([saved,closed],[1,1])
})
