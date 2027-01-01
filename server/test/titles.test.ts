import assert from 'node:assert/strict';
import {test,type TestContext} from 'node:test';
import {randomUUID} from 'node:crypto';
import {mkdtemp,rm} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {createApp} from '../src/app.js';
import type {CodexEngine, TitleInput} from '../src/types.js';
import {Codex} from '../src/codex.js';
import {TitleError} from '../src/title-error.js';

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

test('title RPC explicitly provides both instructions and never restores a local environment',async t=>{
  const script=String.raw`
  const assert=require('node:assert/strict');
  const send=x=>process.stdout.write(JSON.stringify(x)+'\n');
  require('node:readline').createInterface({input:process.stdin}).on('line',line=>{
    const {id,method,params:p}=JSON.parse(line);
    if(method==='initialize'){
      assert.equal(p.capabilities.experimentalApi,true);
      return send({id,result:{}});
    }
    if(method==='thread/start'){
      assert.equal(p.ephemeral,true);
      assert.equal(p.isolatedDynamicTools,true);
      assert.equal(p.allowProviderModelFallback,false);
      assert.equal(p.sandbox,'read-only');
      assert.equal(p.approvalPolicy,'never');
      assert.deepEqual(p.environments,[]);
      assert.deepEqual(p.dynamicTools,[]);
      assert.ok(p.baseInstructions?.length && p.developerInstructions?.length);
      assert.equal(p.model,'my-title-model');
      return send({id,result:{isolatedDynamicTools:true,model:p.model,cwd:p.cwd,thread:{id:'one',ephemeral:true}}});
    }
    if(method==='turn/start'){
      assert.deepEqual(Object.keys(p).sort(),['environments','input','threadId']);
      assert.deepEqual(p.environments,[]);
      assert.equal(p.input.length,1);
      assert.deepEqual(JSON.parse(p.input[0].text),{style:'最多12个字',excerpt:'给图片加上雪景'});
      const params={threadId:p.threadId,turnId:'turn'};
      send({id,result:{turn:{id:'turn'}}});
      send({method:'error',params:{...params,willRetry:true,error:{message:'temporary'}}});
      send({method:'item/agentMessage/delta',params:{...params,itemId:'a',delta:'冬日'}});
      send({method:'turn/completed',params:{...params,turn:{id:'turn',status:'completed',
        items:[{type:'agentMessage',id:'a',text:'冬日雪景'}]}}});
    }
  });`;
  const engine=new Codex(process.execPath,['--input-type=commonjs','-e',script]);
  t.after(()=>engine.close());
  const title=await engine.title({kind:'image',model:'my-title-model',instructions:'最多12个字',text:'给图片加上雪景'},AbortSignal.timeout(5000));
  assert.equal(title,'冬日雪景');
});

test('model check uses only its fixed example and never masks failure with a local title',async t=>{
  const inputs:TitleInput[]=[];
  const {app,turns,get,post}=await setup(t,async input=>{
    inputs.push(input);
    if(inputs.length===1) throw new TitleError('isolation');
    if(inputs.length===2) throw Error('secret-key and private response');
    if(inputs.length===3) return '第一行\n第二行';
    return '周末读书会';
  });
  const payload={action:'test'};
  const before=turns.db.list();
  assert.equal((await app.inject({method:'POST',url:'/titles',payload})).statusCode,401);
  assert.equal((await post({...payload,text:'do not send'})).statusCode,400);
  assert.equal((await get()).json().canTest,true);
  const unsupported=await post(payload);
  assert.equal(unsupported.statusCode,422);
  assert.match(unsupported.json().message,/隔离/);
  const outage=await post(payload);
  assert.equal(outage.statusCode,422);
  assert.doesNotMatch(outage.body,/secret-key|private response/);
  assert.match((await post(payload)).json().message,/单行标题/);
  const ok=(await post(payload)).json();
  assert.equal(ok.sample,'周末读书会');
  assert.equal(ok.pending+ok.completed+ok.failed,0);
  assert.equal((await get()).json().sample,undefined);
  assert.ok(inputs.every(input=>input.text==='为周末读书会安排阅读和讨论时间。'));
  assert.deepEqual(turns.db.list(),before);
});

test('retry all 15 conversation and 9 image fallbacks exactly once without replacing manual titles', async t=>{
  let online=false;
  const calls:TitleInput[]=[];
  const {turns,get,post,settled}=await setup(t,async input=>{
    calls.push(input);
    if(!online)throw new TitleError('isolation');
    return input.kind==='image'?'雨夜风景':'整理周末安排';
  });
  const settings={action:'settings',enabled:false,model:'gpt-6.2-sol',instructions:'突出任务目标和画面主体 限制 12 个字以内'};
  await post(settings);
  const chats=Array.from({length:16},()=>randomUUID());
  for(const [i,id] of chats.entries()){
    if(i<9)assert.equal((await post(picture(id,'生成一张雨夜风景图'+i),'/image-message')).statusCode,200);
    else{
      await post({id,requestId:randomUUID(),text:'安排周末活动'+i},'/send');
      await turns.active.get(id)?.completion;
    }
  }
  await post({id:chats[15],title:'我的标题'},'/chat');
  assert.equal((await post({action:'organize'})).json().pending,24);
  await settled();
  const failed=(await get()).json();
  assert.equal(failed.failed,24);
  assert.match(failed.issue,/隔离/);
  assert.equal(turns.db.list().filter(c=>c.titleSource==='fallback').length,15);
  const fallbackImages=()=>Number(turns.db.db.prepare('SELECT count(*) n FROM image_titles WHERE fallback=1').get()?.n);
  assert.equal(fallbackImages(),9);
  online=true;
  assert.equal((await post({action:'organize'})).json().pending,24);
  await settled();
  const done=(await get()).json();
  assert.equal(done.completed,24);
  assert.equal(done.failed,0);
  assert.equal(done.issue,undefined);
  assert.equal(calls.length,48);
  assert.ok(calls.every(c=>c.model===settings.model && c.instructions===settings.instructions));
  assert.equal(turns.db.list().filter(c=>c.title==='整理周末安排').length,15);
  assert.equal(turns.db.get(chats[15])?.title,'我的标题');
  assert.equal(fallbackImages(),0);
  assert.equal((await get('/library?filter=images')).json().items.filter((i:{title:string})=>i.title==='雨夜风景').length,9);
  assert.equal((await post({action:'organize'})).json().pending,0);
});
