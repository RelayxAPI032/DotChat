import {test} from 'node:test';
import assert from 'node:assert/strict';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {randomUUID} from 'node:crypto';
import {createApp} from '../src/app.js';
import {Codex} from '../src/codex.js';
import {modelCatalog,effortFallback,picker} from '../src/models.js';

const script = String.raw`
const assert = require('node:assert/strict')
const send = v => process.stdout.write(JSON.stringify(v)+'\n')
const level = reasoningEffort => ({reasoningEffort,description:'hidden internal metadata'})
require('node:readline').createInterface({input:process.stdin}).on('line', line=>{
  const {id, method, params:p} = JSON.parse(line)
  const reply = result => send({id,result})
  if (method === 'initialize') return reply({})
  if (method === 'initialized') return
  if (method === 'config/read') {
    assert.deepEqual(p,{includeLayers:false,excludeOrigins:true})
    return reply({config:{model:'relay-X',model_provider:'private-provider',
      model_reasoning_effort:'persistent',model_catalog_json:'/not-for-client',
      developer_instructions:'private instructions'},origins:{x:'private path'}})
  }
  if (method === 'model/list') {
    assert.equal(p.modelProvider,'private-provider')
    assert.equal(p.includeHidden,false)
    return reply(p.cursor ? {data:[
      {id:'relay-X',supportedReasoningEfforts:[level('ultra'),level('persistent')]},
      {id:'not-shown',hidden:true}
    ]} : {data:[
      {id:'catalog-default',isDefault:true,defaultReasoningEffort:'medium',supportedReasoningEfforts:[level('medium')]},
      {model:'relay-X',id:'other',displayName:'Relay X',defaultReasoningEffort:'low',
        supportedReasoningEfforts:[level('low'),level('ultra')]}
    ],nextCursor:'more'})
  }
  if (method === 'thread/start') {
    assert.equal(p.model,'relay-X')
    return reply({thread:{id:'session',cwd:p.cwd}})
  }
  if (method === 'turn/start') {
    assert.equal(p.model,'relay-X')
    assert.equal(p.effort,'persistent')
    reply({turn:{id:'turn'}})
    return send({method:'turn/completed',params:{threadId:'session',turn:{id:'turn',status:'completed',items:[
      {id:'a',type:'agentMessage',text:'accepted'}
    ]}}})
  }
  assert.fail('unexpected RPC method')
})
`;
const codex = (src = script) => new Codex(process.execPath,['--input-type=commonjs','-e',src]);

test('config/read selects the provider and default, merging paginated efforts without exposing config', async t=>{
  const engine=codex();
  t.after(()=>engine.close());
  assert.deepEqual(await engine.models(),[
    {id:'catalog-default',efforts:['medium'],defaultEffort:'medium'},
    {id:'relay-X',displayName:'Relay X',efforts:['low','ultra','persistent'],defaultEffort:'persistent',isDefault:true},
  ]);
});

test('missing relay catalog retains configuration defaults without inventing any level',async t=>{
  const engine=codex(script.replace("if (method === 'model/list') {",
    "if (method === 'model/list') {return send({id,error:{code:-32601,message:'unsupported'}});"));
  t.after(()=>engine.close());
  assert.deepEqual(await engine.models(),[
    {id:'relay-X',efforts:[],isDefault:true,defaultEffort:'persistent'},
  ]);
});

test('older model/list implementations may reject a provider argument', async t=>{
  const engine=codex(script.replace("assert.equal(p.modelProvider,'private-provider')",
    "if (p.modelProvider) return send({id,error:{code:-32602,message:'unsupported argument'}})"));
  t.after(()=>engine.close());
  const models=await engine.models();
  const chosen=models.find(row=>row.isDefault);
  assert.equal(chosen?.id,'relay-X');
  assert.deepEqual(chosen?.efforts,['low','ultra','persistent']);
});

test('the relay allowlist remains accessible when the model service is unavailable',async t=>{
  const dir=await mkdtemp(join(tmpdir(),'dotchat-allowlist-'));
  const engine=codex();
  engine.close();
  const {app,auth}=await createApp(dir,engine,[],['relay-B','relay-A','relay-B']);
  t.after(async()=>{await app.close();await rm(dir,{recursive:true,force:true,maxRetries:5})});
  const pair=await app.inject({method:'POST',url:'/pair',payload:{code:auth.issue()}});
  const headers={authorization:'Bearer '+pair.json().token};
  const response=await app.inject({url:'/models',headers});
  assert.deepEqual(response.json(),[{id:'relay-B',efforts:[]},{id:'relay-A',efforts:[]}]);
});

test('fallback levels apply only to models lacking upstream capabilities',()=>{
  const catalog=modelCatalog([
    {model:'alpha',id:'label',isDefault:true,defaultReasoningEffort:'medium',supportedReasoningEfforts:['medium','max']},
    {id:'beta'},
  ],'','');
  const fallback=effortFallback('{"alpha":["high","persistent"],"beta":["fast","fast"],"other":["medium"]}');
  assert.deepEqual(picker(catalog,['missing','beta','alpha','beta'],fallback),[
    {id:'missing',efforts:[]},
    {id:'beta',efforts:['fast']},
    {id:'alpha',efforts:['medium','max'],isDefault:true,defaultEffort:'medium'},
  ]);
  assert.equal(picker(catalog,[],fallback).at(-1)?.id,'other');
  assert.throws(()=>effortFallback('{"broken":"private data"}'), /DOTCHAT_MODEL_EFFORTS/);
});

test('authenticated model picker respects allowlist and POST /send reaches turn/start unchanged',async t=>{
  const dir=await mkdtemp(join(tmpdir(),'dotchat-model-'));
  const {app,auth,turns}=await createApp(dir,codex(),[],['missing','relay-X']);
  t.after(async()=>{await app.close();await rm(dir,{recursive:true,force:true,maxRetries:5})});
  const pair=await app.inject({method:'POST',url:'/pair',payload:{code:auth.issue()}});
  const headers={authorization:'Bearer '+pair.json().token};
  assert.equal((await app.inject('/models')).statusCode,401);
  assert.deepEqual((await app.inject({url:'/models',headers})).json(),[
    {id:'missing',efforts:[]},
    {id:'relay-X',displayName:'Relay X',efforts:['low','ultra','persistent'],defaultEffort:'persistent',isDefault:true},
  ]);
  const id=randomUUID();
  const sent=await app.inject({method:'POST',url:'/send',headers,payload:{
    id,requestId:randomUUID(),text:'test',model:'relay-X',effort:'persistent'
  }});
  assert.equal(sent.statusCode,200);
  await turns.active.get(id)?.completion;
  const messages=(await app.inject({url:'/messages?id='+id,headers})).json().messages;
  assert.equal(messages.at(-1).text,'accepted');
});
