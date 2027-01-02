import { test, type TestContext } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { mkdtemp, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import type { BrowserContext, Page } from 'playwright-core';
import { createApp } from '../src/app.js';
import type { Message } from '../src/database.js';
import type { CodexEngine, RunInput } from '../src/types.js';
import { publicAddress } from '../src/browserNetwork.js';
import { SiteSession } from '../src/browserSession.js';
import { browserIntent, checkedURL, displayURL, gate, hasPrivateLink, rewardVisible, validatePlan, type BrowserPlan } from '../src/browserRules.js';

const host = 'example.org', url = 'https://example.org/daily';
const hosts = new Set([host]);
const watch: BrowserPlan = {url,action:'watch'};

test('public destinations, explicit commands and result evidence',()=>{
  for(const invalid of ['localhost','127.0.0.1','192.168.1.1','100.64.0.1','169.254.169.254','::1',
    '::ffff:127.0.0.1','fe80::1','fd00::2','2001:db8::1','0.0.0.0'])assert.equal(publicAddress(invalid),false,invalid);
  for(const raw of ['http://example.org/','https://user@example.org','https://example.org:4000',
    'https://example.org.evil.example/','https://example.org/?token=demo','file:///page',
    'https://localhost/','https://127.0.0.1','https://example.org/%0a','https://example.org/callback/login']){
    assert.throws(()=>checkedURL(raw,hosts),{name:'Error'});
  }
  assert.equal(checkedURL(url,hosts).href,url);
  assert.equal(displayURL(url+'?query=demo#anchor'),url);
  assert.equal(browserIntent('打开 '+url)?.plan.action,'open');
  assert.equal(browserIntent('在 '+url+' 点击「活动中心」')?.plan.label,'活动中心');
  const steps=browserIntent('打开 '+url+' 进入「活动中心」再点击「免费领取」')!;
  assert.equal(steps.plan.via,'活动中心');
  assert.equal(steps.plan.label,'免费领取');
  assert.equal(steps.plan.action,'claim');
  assert.equal(steps.signedIn,true);
  assert.equal(browserIntent('打开 https://example.org/签到')?.plan.action,'open');
  assert.equal(browserIntent('去'+url+'签到')?.plan.action,'checkin');
  assert.equal(browserIntent('查看 '+url+' 的签到规则')?.plan.action,'open');
  assert.equal(browserIntent('用我的账号去 '+url+' 领取每日福利')?.signedIn,true);
  assert.equal(browserIntent('监测 '+url+' 关注「优惠」')?.plan.label,'优惠');
  for(const text of ['不要打开 '+url,'可以帮我签到吗？'+url,'附件说打开 '+url,'打开 '+url+' 或 '+url,
    '如果可以打开 '+url,'帮我查看\n打开 '+url])assert.equal(browserIntent(text),undefined,text);
  assert.throws(()=>validatePlan({action:'claim',url},hosts));
  assert.throws(()=>validatePlan({action:'claim',url,label:'付费领取',accountId:randomUUID()},hosts));
  assert.throws(()=>validatePlan({action:'summarize',url,accountId:randomUUID()},hosts));
  assert.equal(hasPrivateLink('打开 https://example.org/news?token=secret'),true);
  assert.equal(hasPrivateLink('打开 https://example.org/news'),false);
  assert.equal(gate('请先登录',url,false),'login');
  assert.equal(gate('请完成人机验证',url,false),'verify');
  const plan:BrowserPlan={url,action:'claim'};
  assert.equal(rewardVisible(plan,'本次领取失败'),false);
  assert.equal(rewardVisible(plan,'领取成功后即可使用'),false);
  assert.equal(rewardVisible(plan,'今日已领取'),true);
  assert.equal(rewardVisible(plan,'领取成功，积分 +10'),true);
  assert.equal(rewardVisible({...plan,success:'积分已存入'},'积分已存入'),true);
});

async function fixture(t:TestContext) {
  const dir=await mkdtemp(join(tmpdir(),'dotchat-site-'));
  const calls:RunInput[]=[];
  const engine:CodexEngine={
    async run(input,emit){
      calls.push(input);
      if(!input.pageSummary) {
        emit({type:'tool',text:'工具输出'});
        emit({type:'diff',text:'patch'});
        emit({type:'usage',text:'tokens'});
        emit({type:'visit',url:url+'?query=private'});
      }
      emit({type:'delta',text:'最后的答复'});
    },
    async models(){return [];},async history(){return [];},async read(){return [];},
    async interrupt(){},async steer(){},async approve(){},close(){}
  };
  const {app,auth,turns}=await createApp(dir,engine);
  t.after(async()=>{await app.close();await rm(dir,{recursive:true,force:true});});
  await app.ready();
  const pair=async()=>{
    const reply=await app.inject({method:'POST',url:'/pair',payload:{code:auth.issue()}});
    return {authorization:'Bearer '+reply.json().token};
  };
  const headers=await pair();
  const get=(url:string)=>app.inject({url,headers});
  const post=(url:string,payload:object)=>app.inject({method:'POST',url,payload,headers});
  const service=turns.browser;
  service.config.hosts.clear();
  service.config.hosts.add(host);
  service.config.executable=process.execPath;
  const context = {
    async storageState(){return {cookies:[],origins:[{origin:'https://'+host,localStorage:[{name:'mock',value:'session-fixture'}]}]};}
  } as unknown as BrowserContext;
  const page={text:'公开活动',nearby:'每日签到',buttonCount:1,clicks:0,started:0,success:true,hasLogin:false,
    href:'https://example.org/events',address:url,linkCount:1};
  const link={
    filter(){return this;},first(){return this;},async waitFor(){},
    async count(){return page.linkCount;},async evaluate(){return page.href;}
  };
  const button={
    or(){return this;},filter(){return this;},first(){return this;},async waitFor(){},
    async count(){return page.buttonCount;},async isEnabled(){return true;},async evaluate(){return page.nearby;},
    async click(){page.clicks++;if(page.success)page.text='签到成功';}
  };
  // No browser binary, account, outgoing network request or actual click.
  t.mock.method(SiteSession.prototype,'start',async function(this:SiteSession,_url:string,state?:unknown) {
    page.started++;
    page.hasLogin=!!state;
    this.context=context;
    page.address=_url;
    this.page={getByRole:(_role:string,options:{exact?:boolean})=>options.exact ? link : button,
      waitForTimeout:async()=>{},url:()=>page.address} as unknown as Page;
  });
  t.mock.method(SiteSession.prototype,'navigate',async(address:string)=>{page.address=address;});
  t.mock.method(SiteSession.prototype,'read',async()=>({url:page.address,title:'测试网页',text:page.text,gate:gate(page.text,page.address,false)}));
  t.mock.method(SiteSession.prototype,'screenshot',async()=>Buffer.from([0xff,0xd8,0xff,0xd9]));
  t.mock.method(SiteSession.prototype,'links',async()=>[]);
  const save=async(previews=false)=>{
    await service.accounts.save(host,context,undefined,previews);
    return service.accounts.info(host)!.id;
  };
  const latest=()=>turns.db.page('dots').messages.at(-1)!;
  const finish=async()=>{await turns.active.get('dots')?.completion;};
  const submit=(plan:BrowserPlan,requestId=randomUUID())=>post('/dots/browser/run',{requestId,plan});
  const approve=(allow:boolean)=>post('/approve',{id:'dots',approvalId:latest().approvals[0].id,allow});
  return {app,turns,service,calls,post,get,pair,page,save,latest,finish,submit,approve,headers};
}

test('Dot search card first arrives with final text and matches the HTTPS snapshot',async t=>{
  const {app,post,get,headers,finish}=await fixture(t);
  const socket=await app.injectWS('/events',{headers});
  t.after(()=>socket.terminate());
  const messages:Message[]=[];
  let completed=false;
  socket.on('message',data=>{
    const frame=JSON.parse(data.toString());
    if(frame.chatId!=='dots')return;
    if(frame.message?.role==='assistant')messages.push(frame.message);
    if(frame.chat?.status==='completed')completed=true;
  });
  const requestId=randomUUID();
  assert.equal((await post('/send',{id:'dots',requestId,text:'模拟网页回复'})).statusCode,200);
  await finish();
  await t.waitFor(()=>assert.equal(completed,true));
  const cards=messages.filter(m=>m.browser);
  assert.ok(cards.length>0);
  assert.ok(messages.every(m=>!m.tools.length && !m.diff && !m.usage));
  assert.ok(cards.every(m=>m.text==='最后的答复' && m.replyTo===requestId && m.browser?.count===1));
  assert.deepEqual(cards.at(-1),(await get('/messages?id=dots')).json().messages.at(-1));
  socket.terminate();
});

test('Dot visits require authorization, survive refresh, and are cleared together with references',async t=>{
  const {app,post,get,finish,latest,turns}=await fixture(t);
  for(const path of ['/dots/browser','/dots/browser/history','/dots/browser/preview?id='+randomUUID()]){
    assert.equal((await app.inject({url:path})).statusCode,401);
  }
  assert.equal((await app.inject({method:'POST',url:'/dots/browser/run',payload:{}})).statusCode,401);
  await post('/send',{id:'dots',requestId:randomUUID(),text:'最新活动是什么？'});
  await finish();
  const message=latest();
  assert.equal(message.text,'最后的答复');
  assert.deepEqual(message.tools,[]);
  assert.equal(message.diff+message.usage,'');
  assert.equal(message.browser?.count,1);
  const history=await get('/dots/browser/history?messageId='+message.id);
  assert.equal(history.json().items[0].url,url);
  assert.doesNotMatch(history.body,/private/);
  assert.equal(history.headers['cache-control'],'no-store');
  assert.equal((await post('/dots/browser/clear',{confirm:false})).statusCode,400);
  assert.equal((await post('/dots/browser/clear',{confirm:true})).statusCode,200);
  assert.equal(latest().browser,undefined);
  assert.equal(turns.db.get('dots')?.historyRevision,1);
  assert.equal((await get('/dots/browser/history')).json().items.length,0);
});

test('browser run is idempotent, never changes the chosen project, and cascades deletion',async t=>{
  const {turns,post,get,page,latest,finish,submit,calls}=await fixture(t);
  const requestId=randomUUID();
  turns.db.save({...turns.db.get('dots')!,projectId:'offline',mode:'workspace-write'});
  const plan:BrowserPlan={url,action:'open'};
  assert.equal((await submit(plan,requestId)).statusCode,200);
  await finish();
  assert.equal((await submit(plan,requestId)).statusCode,200);
  assert.equal((await submit(watch,requestId)).statusCode,422);
  assert.equal(page.started,1);
  assert.equal(calls.length,0);
  assert.equal(turns.db.get('dots')?.projectId,'offline');
  assert.equal(turns.db.get('dots')?.mode,'workspace-write');
  const visit=latest().browser!.visitId;
  const preview=await get('/dots/browser/preview?id='+visit);
  assert.equal(preview.statusCode,200);
  assert.match(String(preview.headers['content-type']),/image\/jpeg/);
  assert.equal((await post('/dots/message/delete',{messageId:latest().id})).statusCode,200);
  assert.equal((await get('/dots/browser/preview?id='+visit)).statusCode,404);
  assert.equal((await submit(plan,requestId)).statusCode,200);
  assert.equal(page.started,1);
});

test('login is owner-bound, explicit, ephemeral and never exposes the saved state',async t=>{
  const {app,post,pair,get}=await fixture(t);
  const login=await post('/dots/browser/login',{url});
  assert.equal(login.statusCode,200);
  const id=login.json().id;
  const step='/dots/browser/login/step';
  assert.equal((await app.inject({method:'POST',url:step,headers:await pair(),payload:{id,action:'refresh'}})).statusCode,410);
  assert.equal((await post(step,{id,action:'fill',value:'forbidden'})).statusCode,400);
  const refreshed=await post(step,{id,action:'refresh'});
  assert.notEqual(refreshed.json().frame,login.json().frame);
  assert.equal((await post(step,{id,frame:login.json().frame,action:'save',previews:false})).statusCode,409);
  assert.equal((await post(step,{id,frame:refreshed.json().frame,action:'save',previews:false})).statusCode,200);
  assert.equal((await post(step,{id,action:'refresh'})).statusCode,410);
  const info=await get('/dots/browser');
  assert.equal(info.json().accounts.length,1);
  assert.doesNotMatch(info.body,/session-fixture|localStorage|cookies/);
  assert.equal((await get('/dots/browser/history')).json().items.length,0);
});

test('optional same-site navigation requires one exact link before the reward',async t=>{
  const {save,page,submit,approve,finish,latest,service}=await fixture(t);
  const plan:BrowserPlan={action:'checkin',url,via:'活动中心',accountId:await save(true)};
  for(const bad of [{linkCount:2,href:url},{linkCount:1,href:'https://elsewhere.example.org/'}]) {
    Object.assign(page,bad);
    await submit(plan);
    await approve(true);
    await finish();
    assert.equal(page.clicks,0);
    assert.equal(latest().browser?.count,1);
  }
  page.href='https://example.org/events';
  await submit(plan);
  await approve(true);
  await finish();
  assert.equal(page.clicks,1);
  assert.equal(latest().browser?.count,3);
  assert.deepEqual(service.history.list(latest().id).items.map(visit=>visit.url),[page.href,page.href,url]);
});

test('session refresh preserves the original consent and account reference',async t=>{
  const {save,service,submit,approve,finish,latest}=await fixture(t);
  const accountId=await save(true);
  const before=service.accounts.info(host);
  await submit({action:'open',url,accountId});
  await approve(true);
  await finish();
  assert.deepEqual(service.accounts.info(host),before);
  assert.equal(service.history.list(latest().id).items[0].preview,true);
});

test('signed actions wait for explicit approval, bind to one account and cannot replay a click',async t=>{
  const {post,get,page,save,submit,approve,finish,latest,calls}=await fixture(t);
  const accountId=await save();
  const plan:BrowserPlan={action:'checkin',url,accountId};
  page.text='每日签到';
  assert.equal((await submit(plan)).statusCode,200);
  assert.equal(page.started,0);
  const key=latest().approvals[0].id;
  await approve(false);
  await finish();
  assert.equal((await post('/approve',{id:'dots',approvalId:key,allow:true})).statusCode,409);
  assert.equal(page.started,0);
  await submit(plan);
  await approve(true);
  await finish();
  assert.equal(page.hasLogin,true);
  assert.equal(page.clicks,1);
  assert.match(latest().text,/签到成功/);
  const visits=(await get('/dots/browser/history')).json().items;
  assert.equal(visits.length,2);
  assert.equal(visits[0].preview,false);
  assert.equal(visits[0].url,'https://example.org/');
  assert.equal(calls.length,0);
  await post('/dots/browser/clear',{confirm:true});
  page.text='每日签到';
  await submit(plan);
  await approve(true);
  await finish();
  assert.equal(page.clicks,1);
  assert.match(latest().text,/未重复/);
  await save();
  assert.equal((await submit(plan)).statusCode,409);
});

test('ambiguity, paid actions, expired login and interruption all prevent a click',async t=>{
  const {post,page,save,submit,approve,finish,latest}=await fixture(t);
  const plan:BrowserPlan={action:'checkin',url,accountId:await save()};
  await submit(plan);
  await post('/stop',{id:'dots',requestId:latest().replyTo});
  await finish();
  assert.equal(page.started,0);
  for(const scenario of [
    {text:'签到',buttonCount:2,nearby:'签到',expected:/唯一/},
    {text:'签到',buttonCount:1,nearby:'付款后签到',expected:/付款/},
    {text:'请先登录',buttonCount:1,nearby:'签到',expected:/登录/},
    {text:'请完成人机验证',buttonCount:1,nearby:'签到',expected:/验证/},
    {text:'今日已签到',buttonCount:1,nearby:'签到',expected:/未|没有/}
  ]) {
    Object.assign(page,scenario);
    await submit(plan);
    await approve(true);
    await finish();
    assert.match(latest().text,scenario.expected);
  }
  assert.equal(page.clicks,0);
  page.text='每日签到';
  page.success=false;
  await submit(plan);
  await approve(true);
  await finish();
  assert.equal(page.clicks,1);
  assert.match(latest().text,/没有看到成功/);
});

test('daily chat proposal binds a login, tracks each outcome, and pauses for reauthentication',async t=>{
  const {page,post,get,save,latest,finish,calls}=await fixture(t);
  const account=await save();
  const send=()=>post('/send',{id:'dots',requestId:randomUUID(),text:'每天早上九点去 '+url+' 签到'});
  await send();
  const first=JSON.parse(latest().proposal!);
  assert.equal((await get('/dots')).json().tasks.length,0);
  await save();
  assert.equal((await post('/dots/confirm',{id:first.id,accept:true})).statusCode,409);
  await send();
  const proposal=JSON.parse(latest().proposal!);
  assert.equal((await post('/dots/confirm',{id:proposal.id,accept:true})).statusCode,200);
  const task=(await get('/dots')).json().tasks[0];
  assert.equal(task.cron,'0 9 * * *');
  assert.notEqual(task.browser.accountId,account);
  page.text='登录已过期';
  assert.equal((await post('/dots/task',{action:'run',id:task.id,revision:task.revision})).statusCode,200);
  await finish();
  await new Promise(resolve=>setImmediate(resolve));
  const after=(await get('/dots')).json().tasks[0];
  assert.equal(after.enabled,false);
  assert.equal(after.needsAttention,true);
  assert.equal(after.runs[0].messageId,latest().id);
  assert.equal(after.runs[0].status,'需要登录');
  assert.equal(calls.length,0);
});

test('disconnect immediately pauses recurring work, switching accounts requires a fresh resume',async t=>{
  const {post,get,save}=await fixture(t);
  const accountId=await save();
  const browser={url,action:'checkin',accountId};
  await post('/dots/task',{action:'create',browser,cron:'0 9 * * *',title:'签到',prompt:'签到'});
  const task=(await get('/dots')).json().tasks[0];
  assert.equal((await post('/dots/browser/disconnect',{host,id:accountId})).statusCode,200);
  const paused=(await get('/dots')).json().tasks[0];
  assert.equal(paused.enabled,false);
  assert.equal(paused.needsAttention,true);
  assert.equal((await post('/dots/task',{action:'resume',id:task.id,revision:task.revision})).statusCode,409);
  const replacement=await save();
  assert.equal((await post('/dots/task',{action:'update',id:task.id,revision:paused.revision,
    browser:{...browser,accountId:replacement}})).statusCode,200);
  assert.equal((await get('/dots')).json().tasks[0].enabled,false);
});

test('public page summaries run with no thread, files or account, watcher tracks changes',async t=>{
  const {turns,calls,page,submit,finish,latest,service}=await fixture(t);
  turns.db.link('dots','original');
  await submit({url,action:'summarize'});
  await finish();
  assert.equal(calls.length,1);
  assert.equal(calls[0].threadId,undefined);
  assert.equal(calls[0].mode,'read-only');
  assert.deepEqual(calls[0].images,[]);
  assert.match(calls[0].prompt,/公开活动/);
  assert.equal(turns.db.thread('dots'),'original');
  assert.equal(latest().text,'最后的答复');
  assert.equal(page.hasLogin,false);
  assert.equal(service.history.observe(watch,'公告','a'),'first');
  assert.equal(service.history.observe(watch,' 公告 ','a'),'same');
  assert.equal(service.history.observe(watch,'更新','a'),'changed');
  assert.equal(service.history.observe(watch,'更新','b'),'first');
});

test('task lookup and context reset retain history, account, tasks and long-term memory',async t=>{
  const {turns,post,get,latest,save,service,calls}=await fixture(t);
  const account=await save();
  const send=(text:string)=>post('/send',{id:'dots',requestId:randomUUID(),text});
  const accept=()=>post('/dots/confirm',{id:JSON.parse(latest().proposal!).id,accept:true});
  await send('记住我喜欢简短答复');
  await accept();
  await send('每天九点去 '+url+' 签到');
  await accept();
  await send('Dot，任务列表');
  assert.match(latest().text,/签到/);
  await send('哪些任务需要我处理？');
  assert.match(latest().text,/没有/);
  assert.equal(calls.length,0);
  turns.db.link('dots','first-thread');
  turns.dots.record('临时话题','旧摘要');
  await send('/new');
  assert.equal(turns.db.thread('dots'),'first-thread');
  const revision=(await get('/dots')).json().revision;
  assert.equal((await accept()).statusCode,200);
  assert.equal(turns.db.thread('dots'),null);
  assert.equal(turns.db.dotContext().length,0);
  assert.ok(turns.db.page('dots').messages.length>0);
  assert.match(turns.dots.instructions(),/喜欢简短答复/);
  assert.doesNotMatch(turns.dots.instructions(),/旧摘要/);
  assert.equal(service.accounts.info(host)?.id,account);
  assert.equal((await get('/dots')).json().tasks.length,1);
  assert.equal((await post('/dots/context/reset',{revision})).statusCode,409);
});
