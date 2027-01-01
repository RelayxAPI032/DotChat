import assert from 'node:assert/strict';
import {test,type TestContext} from 'node:test';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {createApp} from '../src/app.js';
import type {CodexEngine, TitleInput} from '../src/types.js';
import {Codex} from '../src/codex.js';

async function setup(t:TestContext,title:NonNullable<CodexEngine['title']>){
  const root=await mkdtemp(join(tmpdir(),'dotchat-titles-'));
  const engine:CodexEngine={
    title,async run(_,emit){emit({type:'delta',text:'完成'})},async interrupt(){},async approve(){},async steer(){},
    async models(){return []},async history(){return []},async read(){return []},close(){},
  };
  const {app,auth,turns}=await createApp(root,engine,[],['chat-model']);
  t.after(async()=>{await app.close();await rm(root,{recursive:true,force:true,maxRetries:5})});
  const pair=await app.inject({method:'POST',url:'/pair',payload:{code:auth.issue()}});
  const headers={authorization:'Bearer '+pair.json().token};
  const get=(url='/titles')=>app.inject({url,headers});
  const post=(payload:object,url='/titles')=>app.inject({method:'POST',url,headers,payload});
  const settled=()=>t.waitFor(async()=>assert.equal((await get()).json().pending,0));
  return {app,turns,get,post,settled};
}
const picture=(id:string,prompt:string)=>({
  id,requestId:randomUUID(),prompt,image:{name:'x.png',data:'eA=='},
});

test('title requests are paired, separate from chat and images, and allow custom model IDs',async t=>{
  const calls:TitleInput[]=[];
  const {app,turns,get,post,settled}=await setup(t,async input=>{
    calls.push(input);
    return input.kind==='chat'?'修复聊天记录':'城市夜景';
  });
  assert.equal((await app.inject('/titles')).statusCode,401);
  assert.equal((await get()).json().model,'codex-review');
  const settings={action:'settings',enabled:true,model:'my/private-model',instructions:'尽量简洁'};
  assert.equal((await post({...settings,instructions:'a'.repeat(1001)})).statusCode,400);
  assert.equal((await post(settings)).statusCode,200);
  const id=randomUUID();
  await post({id,requestId:randomUUID(),text:'修复聊天记录 token=private',model:'chat-model'},'/send');
  await turns.active.get(id)?.completion;
  await t.waitFor(()=>assert.equal(turns.db.get(id)?.title,'修复聊天记录'));
  const image=picture(id,'蓝色的城市夜景');
  await post(image,'/image-message');
  await post(image,'/image-message');
  await settled();
  assert.equal(calls.length,2);
  assert.equal(calls[0].text.includes('private'),false);
  assert.deepEqual(calls[1],{kind:'image',model:settings.model,instructions:settings.instructions,text:image.prompt});
  assert.equal((await get('/library')).json().items[0].title,'城市夜景');
  assert.equal(turns.db.get(id)?.model,'chat-model');
  assert.equal(turns.db.page(id).messages.length,4);
  await post({id,delete:true},'/chat');
  assert.equal(turns.db.db.prepare('SELECT 1 FROM image_titles').get(),undefined);
});

test('manual history repair preserves manual names and hidden images and falls back on model error',async t=>{
  let calls=0;
  const {post,get,turns,settled}=await setup(t,async()=>{calls++;throw Error('private')});
  await post({action:'settings',enabled:false,model:'other',instructions:''});
  const id=randomUUID(),other=randomUUID();
  await post(picture(id,'绘制一张彩色油画'),'/image-message');
  const entry=(await get('/library')).json().items[0];
  await post({action:'remove',id:entry.id},'/library');
  await post({id:other,requestId:randomUUID(),text:'原名'},'/send');
  await turns.active.get(other)?.completion;
  await post({id:other,title:'手工命名'},'/chat');
  assert.equal(calls,0);
  assert.equal((await post({action:'organize',id:other})).statusCode,409);
  assert.equal((await post({action:'organize'})).json().pending,1);
  await settled();
  assert.equal(calls,1);
  assert.equal((await get()).json().failed,1);
  assert.equal(turns.db.get(id)?.title,'彩色油画');
  assert.equal(turns.db.get(other)?.title,'手工命名');
});

test('unsupported Codex cannot receive excerpts without confirming tool isolation',async t=>{
  const script=String.raw`
  const send=x=>process.stdout.write(JSON.stringify(x)+'\n');
  require('node:readline').createInterface({input:process.stdin}).on('line',line=>{
    const {id,method,params}=JSON.parse(line);
    if(method==='initialize')return send({id,result:{}});
    if(method==='thread/start')return send({id,result:{model:params.model,thread:{id:'one',ephemeral:true}}});
    if(method==='turn/start')return send({id,error:{message:'unexpected'}});
  });`;
  const engine=new Codex(process.execPath,['--input-type=commonjs','-e',script]);
  t.after(()=>engine.close());
  await assert.rejects(engine.title({kind:'chat',model:'model',instructions:'',text:'内容'},AbortSignal.timeout(5000)),/独立标题模型/);
});
