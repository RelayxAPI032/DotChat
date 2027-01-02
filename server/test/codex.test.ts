import assert from 'node:assert/strict'
import { test } from 'node:test'
import { Codex } from '../src/codex.js'
import type { EngineEvent, RunInput } from '../src/types.js'

// Exercise a real pipe in both directions. The mock intentionally reuses a
// client RPC id in a server request and sends notifications before replies.
const script = String.raw`
const assert = require('node:assert/strict')
const send = value => process.stdout.write(JSON.stringify(value)+'\n')
const threadId = 'chat'
const turnId = 'task'
const event = (method, params={}, id) => send({method, id, params:{threadId, turnId, ...params}})
const complete = (status='completed', items=[]) => event('turn/completed', {turn:{id:turnId,status,items}})
let state = 0
let prompt = ''
let mode
let isolated = false
require('node:readline').createInterface({input:process.stdin}).on('line', line=>{
  const {id, method, params:p, result, error} = JSON.parse(line)
  const reply = result => send({id, result})
  if (method === 'initialize') { assert.equal(state++,0); return reply({}) }
  if (method === 'initialized') { assert.equal(state++,1); return }
  assert.equal(state,2)
  if (method === 'config/read') return send({id,error:{code:-32601,message:'Method not found'}})
  if (method === 'model/list') {
    return reply(p.cursor ? {data:[{id:'extra'}]} : {
      data:[{model:'base',id:'other',supportedReasoningEfforts:[{reasoningEffort:'high'}]},{id:'hidden',hidden:true}],
      nextCursor:'more'
    })
  }
  if (method === 'thread/list') {
    return reply({data:[{id:'one',cwd:'/project',preview:'question'},{id:'busy',cwd:'/project',status:{type:'active'}}]})
  }
  if (method === 'thread/read') {
    assert.ok(p.includeTurns)
    return reply({thread:{id:p.threadId, turns:[{items:[
      {type:'userMessage',content:[{type:'text',text:'hello'},{type:'localImage',path:'private'}]},
      {type:'reasoning',content:['internal']},
      {type:'agentMessage',text:'world'}
    ]}]}})
  }
  if (method === 'thread/start' || method === 'thread/resume') {
    assert.equal(p.modelProvider,undefined)
    assert.equal(p.cwd,process.cwd())
    mode=p.sandbox
    assert.equal(p.approvalPolicy,mode==='read-only'?'never':'on-request')
    if (p.isolatedDynamicTools) {
      assert.equal(method,'thread/start')
      assert.equal(p.ephemeral,true)
      assert.equal(mode,'read-only')
      assert.deepEqual(p.dynamicTools,[])
      assert.deepEqual(p.environments,[])
      assert.match(p.baseInstructions,/网页摘要/)
      assert.ok(p.developerInstructions)
      isolated=true
      return reply({thread:{id:threadId,cwd:p.cwd,ephemeral:true},model:p.model,
        isolatedDynamicTools:p.model!=='no-isolation'})
    }
    if (method === 'thread/resume') {
      assert.equal(p.threadId,threadId)
      assert.equal(p.developerInstructions, 'testing')
    }
    return reply({thread:{id:threadId,cwd:p.cwd}})
  }
  if (method === 'turn/start') {
    prompt=p.input[0].text
    assert.equal(p.threadId,threadId)
    if (isolated) {
      assert.deepEqual(Object.keys(p).sort(),['environments','input','threadId'])
      assert.deepEqual(p.environments,[])
      assert.equal(p.input.length,1)
      assert.equal(p.input[0].type,'text')
      reply({turn:{id:turnId}})
      return complete('completed',[{type:'agentMessage',id:'a',phase:'final_answer',text:'正文摘要'}])
    }
    assert.equal(p.sandboxPolicy.type,mode==='read-only'?'readOnly':'workspaceWrite')
    assert.equal(p.sandboxPolicy.networkAccess,false)
    if(prompt==='failure') return send({id,error:{message:'401 do-not-repeat-this',code:400}})
    if(prompt==='crash') return process.exit(1)
    if(prompt==='invalid') return process.stdout.write('invalid\n')
    if(prompt==='dot-narration-only'){
      reply({turn:{id:turnId}})
      return complete('completed',[
        {type:'agentMessage',phase:'commentary',id:'a',text:'过程说明'},
        {type:'agentMessage',phase:'partial_answer',id:'b',text:'中间结果'}
      ])
    }
    if(prompt==='dot-final'){
      reply({turn:{id:turnId}})
      event('item/agentMessage/delta',{delta:'过程说明',itemId:'a'})
      event('item/completed',{item:{type:'agentMessage',phase:'commentary',id:'a',text:'过程说明'}})
      event('item/completed',{item:{type:'commandExecution',command:'diagnostic',status:'completed'}})
      event('item/completed',{item:{type:'webSearch',action:{type:'search',query:'ignored'}}})
      const page={type:'webSearch',action:{type:'openPage',url:'https://example.org/news'}}
      event('item/completed',{item:page})
      event('item/agentMessage/delta',{delta:'最终',itemId:'b'})
      const final={type:'agentMessage',id:'b',phase:'final_answer',text:'最终答复'}
      event('item/completed',{item:final})
      return complete('completed',[page,final])
    }
    if(prompt==='stream'){
      assert.equal(p.model,'base')
      assert.equal(p.effort,'high')
      assert.equal(p.input[1].type,'localImage')
      assert.equal(p.input[2].type,'image')
      event('thread/tokenUsage/updated',{turnId:'previous',tokenUsage:{last:{totalTokens:99}}})
      event('item/agentMessage/delta',{delta:'old',itemId:'a',turnId:'previous'})
      event('item/agentMessage/delta',{delta:'wrong',itemId:'a',threadId:'other'})
      const b=Buffer.from(JSON.stringify({method:'item/agentMessage/delta',params:{threadId,turnId,itemId:'a',delta:'中文'}})+'\n')
      const index=b.indexOf('中')+1
      process.stdout.write(b.subarray(0,index))
      process.stdout.write(b.subarray(index))
      reply({turn:{id:turnId}})
      event('item/agentMessage/delta',{delta:'回复',itemId:'a'})
      const first={type:'agentMessage',text:'中文回复！',id:'a'}
      event('item/completed',{item:first})
      event('item/started',{item:{type:'commandExecution',command:'pwd'}})
      event('item/completed',{item:{type:'commandExecution',command:'pwd',aggregatedOutput:'workspace',exitCode:0}})
      event('turn/diff/updated',{diff:'patch'})
      event('thread/tokenUsage/updated',{tokenUsage:{last:{totalTokens:7},modelContextWindow:100}})
      return complete('completed',[first,{type:'agentMessage',text:'done',id:'b'}])
    }
    reply({turn:{id:turnId}})
    if(prompt==='request-file'){
      event('item/started',{item:{type:'fileChange',id:'a',changes:[{path:'app.ts',diff:'+line'}]}})
      return event('item/fileChange/requestApproval',{itemId:'a'},'file')
    }
    if(prompt==='request-command'||prompt==='deny'||prompt==='readonly') {
      return event('item/commandExecution/requestApproval',{command:'pwd',itemId:'b'},3)
    }
    if(prompt==='wait') return event('item/agentMessage/delta',{itemId:'c',delta:'ready'})
    if(prompt==='unknown') return event('other/request',{},'question')
    return complete()
  }
  if(method==='turn/steer'){
    assert.equal(p.threadId,threadId)
    assert.equal(p.expectedTurnId,turnId)
    assert.equal(p.input[0].text,'补充')
    return reply({turnId})
  }
  if(method==='turn/interrupt'){
    assert.deepEqual(p,{threadId,turnId})
    reply({})
    return complete('interrupted')
  }
  if(id===3 || id==='file'){
    assert.equal(result.decision,prompt==='deny'||prompt==='readonly'?'decline':'accept')
    if(id==='file')event('item/completed',{item:{type:'fileChange',status:'completed',id:'a',changes:[{path:'app.ts',diff:'+line'}]}})
    return complete()
  }
  if(id==='question'){ assert.equal(error.code,-32601);return complete() }
  assert.fail('Unexpected method')
})
`

const engine = () => new Codex(process.execPath, ['--input-type=commonjs', '-e', script])
function deferred<T>() {
  let resolve!: (value: T) => void
  let reject!: (error: unknown) => void
  const promise = new Promise<T>((yes, no) => { resolve = yes; reject = no })
  return { promise, resolve, reject }
}
const input = (prompt: string, overrides: Partial<RunInput> = {}): RunInput => ({
  id: prompt, cwd: process.cwd(), mode: 'workspace-write', prompt, images: [], ...overrides,
})

test('Codex: lists models and history, reads only user and assistant messages', async t => {
  const codex = engine()
  t.after(() => codex.close())
  assert.deepEqual(await codex.models(), [{id:'base',efforts:['high']},{id:'extra',efforts:[]}])
  assert.deepEqual(await codex.history(), [{id:'one',cwd:'/project',title:'question'}])
  assert.deepEqual(await codex.read('one'), [{role:'user',text:'hello\n[图片]'},{role:'assistant',text:'world'}])
})

test('Codex: resume isolates replay events and merges split Unicode, deltas and snapshots', async t => {
  const codex = engine()
  t.after(() => codex.close())
  const events: EngineEvent[] = []
  await codex.run(input('stream', {
    threadId: 'chat', instructions: 'testing', model: 'base', effort: 'high',
    images: ['/tmp/example.png', 'data:image/png;base64,AA=='],
  }), e => events.push(e))
  assert.deepEqual(events[0], {type:'thread',threadId:'chat'})
  assert.equal(events.map(e => e.type === 'delta' ? e.text : '').join(''), '中文回复！\n\ndone')
  assert.deepEqual(events.filter(e => e.type === 'usage'), [{type:'usage',text:'7 / 100 tokens'}])
  assert.deepEqual(events.filter(e => e.type === 'diff'), [{type:'diff',text:'patch'}])
  assert.ok(events.some(e => e.type === 'tool' && e.text.includes('workspace')))
})

test('Dot: only the final answer and actual web visits cross the boundary',async t=>{
  const codex=engine()
  t.after(()=>codex.close())
  const events:EngineEvent[]=[]
  await codex.run(input('dot-final',{finalOnly:true}),e=>events.push(e))
  assert.deepEqual(events,[
    {type:'thread',threadId:'chat'},
    {type:'visit',url:'https://example.org/news'},
    {type:'delta',text:'最终答复'}
  ])
  const legacy:EngineEvent[]=[]
  await codex.run(input('stream',{finalOnly:true,model:'base',effort:'high',
    images:['/tmp/example.png','data:image/png;base64,AA==']}),e=>legacy.push(e))
  assert.deepEqual(legacy.filter(e=>e.type==='delta'),[{type:'delta',text:'done'}])
  const partial:EngineEvent[]=[]
  await assert.rejects(codex.run(input('dot-narration-only',{finalOnly:true}),e=>partial.push(e)),/最终答复/)
  assert.ok(!partial.some(e=>e.type==='delta'))
})

test('Codex: webpage excerpts require confirmed isolation, even with the default model', async t => {
  const codex = engine()
  t.after(() => codex.close())
  const job = input('page', {pageSummary:true,finalOnly:true,mode:'read-only',instructions:'只概括正文'})
  const events: EngineEvent[]=[]
  await assert.rejects(codex.run({...job,model:'no-isolation'},e=>events.push(e)),/无法隔离/)
  await assert.rejects(codex.run({...job,threadId:'chat'},e=>events.push(e)),/纯文本/)
  await assert.rejects(codex.run({...job,images:['image']},e=>events.push(e)),/纯文本/)
  await codex.run(job,e=>events.push(e))
  assert.deepEqual(events,[{type:'thread',threadId:'chat'},{type:'delta',text:'正文摘要'}])
})

test('Codex: approvals are run-specific and single use', {timeout: 10_000}, async t => {
  const codex = engine()
  t.after(() => codex.close())
  await Promise.all(['request-file','request-command','deny'].map(async prompt => {
    const events: EngineEvent[] = []
    const waiting = deferred<string>()
    const run = codex.run(input(prompt), e => {
      events.push(e)
      if (e.type === 'approval') waiting.resolve(e.id)
    })
    run.catch(waiting.reject)
    const id = await waiting.promise
    await assert.rejects(codex.approve('other', id, true))
    await assert.rejects(codex.approve(prompt, 'stale', true))
    await codex.approve(prompt, id, prompt !== 'deny')
    await assert.rejects(codex.approve(prompt, id, true))
    await run
    if (prompt === 'request-file') {
      assert.ok(events.some(e => e.type === 'approval' && e.text.includes('app.ts')))
      assert.ok(events.some(e => e.type === 'diff' && e.text.includes('+line')))
    }
  }))
})

test('Codex: read-only approvals fail closed, unsupported methods receive an error', async t => {
  const codex = engine()
  t.after(() => codex.close())
  const events: EngineEvent[] = []
  await codex.run(input('readonly', {mode:'read-only'}), e => events.push(e))
  assert.ok(!events.some(e => e.type === 'approval'))
  await codex.run(input('unknown'), () => {})
})

test('Codex: interrupts running task and rejects duplicate execution', {timeout:10_000}, async t => {
  const codex = engine()
  t.after(() => codex.close())
  const ready = deferred<void>()
  const run = codex.run(input('wait'), e => { if (e.type === 'delta') ready.resolve() })
  run.catch(ready.reject)
  await ready.promise
  await codex.steer('wait','补充')
  await assert.rejects(codex.run(input('wait'), () => {}))
  const aborted = assert.rejects(run, {name:'AbortError'})
  await codex.interrupt('wait')
  await aborted
})

test('Codex: cancel at startup, close and process failures release pending work', async () => {
  const codex = engine()
  const early = assert.rejects(codex.run(input('wait'), () => {}), {name:'AbortError'})
  await codex.interrupt('wait')
  await early
  await assert.rejects(codex.run(input('failure'), () => {}), /认证配置$/)
  await assert.rejects(codex.run(input('invalid'), () => {}), /事件/)
  await assert.rejects(codex.run(input('crash'), () => {}), /断开/)
  await codex.run(input('recovered'), () => {})
  const pending = assert.rejects(codex.run(input('wait'), () => {}))
  codex.close()
  await pending
  await assert.rejects(codex.models())
})
