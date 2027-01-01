import assert from 'node:assert/strict'
import { mkdtemp, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { createApp } from '../src/app.js'
import { Codex } from '../src/codex.js'

test('app/list limits fields, handles a repeated cursor and treats missing flags as false', async t => {
  const agent = new Codex(process.execPath, ['--input-type=commonjs', '-e', String.raw`
    const assert = require('node:assert/strict')
    let pages = 0
    require('node:readline').createInterface({input:process.stdin}).on('line', line => {
      const {id,method,params} = JSON.parse(line)
      const reply = result => process.stdout.write(JSON.stringify({id,result})+'\n')
      if (method === 'initialize') {
        assert.equal(params.capabilities.experimentalApi, true)
        return reply({})
      }
      if (method === 'initialized') return
      assert.equal(method, 'app/list')
      assert.equal(params.limit, 100)
      assert.ok(++pages <= 2)
      if (params.cursor) return reply({data:[
        {id:'a', name:'Duplicate'},
        {id:'b', name:'Mail', isAccessible:'true', installUrl:'https://example.invalid/install'},
        {id:'c', name:'Notes', isEnabled:true, installUrl:'https://chatgpt.com/apps/notes?token=private'}
      ], nextCursor:'more'})
      reply({data:[
        {id:'a', name:'Drive', description:'Files', isEnabled:true, isAccessible:true,
         installUrl:'https://chatgpt.com/apps/drive', labels:{private:'never forward'}},
        {id:'invalid/path', name:'bad'}, {id:'empty', name:' '}
      ], nextCursor:'more'})
    })
  `])
  t.after(() => agent.close())
  assert.deepEqual(await agent.apps(), [
    {id:'a', name:'Drive', description:'Files', isAccessible:true, isEnabled:true,
     installUrl:'https://chatgpt.com/apps/drive'},
    {id:'b', name:'Mail', description:'', isAccessible:false, isEnabled:false},
    {id:'c', name:'Notes', description:'', isAccessible:false, isEnabled:true},
  ])
})

test('connector listing requires pairing, suppresses provider errors and can refresh', async t => {
  const root = await mkdtemp(join(tmpdir(), 'dotchat-plugins-'))
  const engine = new Codex()
  let calls = 0
  engine.apps = async () => {
    if (++calls === 1) throw Error('private-provider-information')
    return [{id:'test', name:'Documents', description:'', isEnabled:true, isAccessible:false}]
  }
  const {app,auth} = await createApp(root, engine)
  t.after(async () => { await app.close(); await rm(root, {recursive:true, force:true}) })
  assert.equal((await app.inject({url:'/plugins'})).statusCode,401)
  assert.equal(calls,0)
  const pair = await app.inject({method:'POST',url:'/pair',payload:{code:auth.issue()}})
  const request = {url:'/plugins',headers:{authorization:'Bearer '+pair.json().token}}
  const failure = await app.inject(request)
  assert.equal(failure.statusCode,503)
  assert.doesNotMatch(failure.body,/private-provider-information/)
  const success = await app.inject(request)
  assert.equal(success.statusCode,200)
  assert.equal(success.headers['cache-control'],'private, no-store')
  assert.deepEqual(success.json(),[{id:'test',name:'Documents',description:'',isEnabled:true,isAccessible:false}])
  assert.equal(calls,2)
})

test('Codex rechecks app authorization for this thread before delivering a structured mention', async t => {
  const engine = new Codex(process.execPath, ['--input-type=commonjs', '-e', String.raw`
    const assert = require('node:assert/strict')
    const send = value => process.stdout.write(JSON.stringify(value)+'\n')
    require('node:readline').createInterface({input:process.stdin}).on('line', line => {
      const {id,method,params} = JSON.parse(line)
      const reply = result => send({id,result})
      if (method === 'initialize') {
        assert.equal(params.capabilities.experimentalApi, true)
        return reply({})
      }
      if (method === 'initialized') return
      if (method === 'thread/start') return reply({thread:{id:'chat',cwd:process.cwd()}})
      if (method === 'app/list') {
        assert.equal(params.threadId, 'chat')
        assert.equal(params.forceRefetch, true)
        return reply({data:[
          {id:'abc',name:'Drive',isEnabled:true,isAccessible:true},
          {id:'disabled',name:'Drive',isEnabled:false,isAccessible:true},
          {id:'revoked',name:'Drive',isEnabled:true,isAccessible:false}
        ]})
      }
      assert.equal(method, 'turn/start')
      assert.deepEqual(params.input[1], {type:'mention',name:'Drive',path:'app://abc'})
      assert.equal(params.sandboxPolicy.type,'readOnly')
      reply({turn:{id:'turn'}})
      send({method:'turn/completed',params:{threadId:'chat',turnId:'turn',turn:{id:'turn',status:'completed',items:[]}}})
    })
  `])
  t.after(() => engine.close())
  const run = (id:string,name='Drive') => engine.run({id,cwd:process.cwd(),prompt:'test',mode:'read-only',
    images:[],connector:{id,name}},()=>{})
  await run('abc')
  for (const id of ['disabled','revoked','unknown']) await assert.rejects(run(id), /应用不可用/)
  await assert.rejects(run('abc','Mail'), /应用不可用/)
})
