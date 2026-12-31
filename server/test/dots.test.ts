import test, {type TestContext} from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, readFileSync, readdirSync, rmSync } from 'node:fs';
import { join } from 'node:path';
import { tmpdir } from 'node:os';
import Fastify from 'fastify';
import { Dots } from '../src/dots.js';

function setup(t: TestContext, run: (prompt:string)=>Promise<void> = async () => {}) {
  const dir = mkdtempSync(join(tmpdir(), 'dotchat-test-'));
  const dots = new Dots(dir, run);
  const app = Fastify();
  dots.routes(app);
  t.after(async () => {
    dots.close();
    await app.close();
    rmSync(dir, {recursive:true, force:true});
  });
  const post = async (path: string, payload: object, status = 200) => {
    const res = await app.inject({method:'POST', url:'/dots/' + path, payload});
    assert.equal(res.statusCode,status,res.body);
    if (status === 200) assert.deepEqual(res.json(),{ok:true});
  };
  const get = async () => (await app.inject({method:'GET',url:'/dots'})).json();
  const propose = (message: string) => {
    const json = dots.propose(message);
    assert.ok(json,message);
    return JSON.parse(json);
  };
  const confirm = async (id: string, accept = true, status = 200) => post('confirm',{id,accept},status);
  return {dots, app, dir, post, get, propose, confirm};
}

test('Dots saves only approved memories and recent summaries, and restores on restart', async t => {
  const {dots,dir,app,get,post,propose,confirm} = setup(t);
  const p = propose('请记住以后项目使用中文注释。');
  assert.equal((await get()).memory,'');
  await confirm(p.id);
  await confirm(p.id);
  await confirm(p.id,false,409);
  assert.equal((await get()).memory,'- 以后项目使用中文注释');
  const status = await app.inject({method:'GET',url:'/dots/proposal?id='+p.id});
  assert.equal(status.json().status,'accepted');
  const old = propose('记住明天开会');
  const body = {role:'简洁回答', user:'上海', memory:'偏好原生界面', timezone:'Asia/Shanghai', revision:1};
  await post('profile', body);
  await post('profile', body,409);
  await confirm(old.id,true,409);
  dots.record('检查项目','已完成');
  assert.ok(dots.instructions().includes('偏好原生界面'));
  assert.equal(readFileSync(join(dir,'dots','MEMORY.md'),'utf8'),body.memory);
  const log = readdirSync(join(dir,'dots','memory'))[0];
  assert.match(log,/^\d{4}-\d{2}-\d{2}\.md$/);
  dots.close();
  const again = new Dots(dir, async () => {});
  t.after(() => again.close());
  assert.ok(again.instructions().includes('已完成'));
  assert.ok(again.instructions().includes('简洁回答'));
  assert.ok(again.instructions().includes('上海'));
});

test('Dots proposes Chinese recurrences, changes, pauses and cancellations', async t => {
  const {dots,get,propose,confirm} = setup(t);
  assert.equal(dots.propose('我的任务有哪些？'),undefined);
  assert.equal(dots.propose('每天早上 26:30 帮我报时'),undefined);
  assert.equal(dots.propose('每天早上九点'),undefined);
  const p = propose('以后每天早上 9 点检查项目状态。');
  assert.equal((await get()).tasks.length,0);
  await confirm(p.id);
  await confirm(p.id);
  const {tasks} = await get();
  assert.equal(tasks.length,1);
  assert.equal(tasks[0].cron,'0 9 * * *');
  assert.equal(tasks[0].prompt,'检查项目状态');
  assert.ok(dots.instructions().includes('检查项目状态'));
  const old = propose('暂停这个任务');
  await confirm(propose('改成每个工作日上午十点半。').id);
  assert.equal((await get()).tasks[0].cron,'30 10 * * 1-5');
  await confirm(old.id,true,409);
  await confirm(propose('暂停这个任务。').id);
  assert.equal((await get()).tasks[0].enabled,false);
  await confirm(propose('恢复这个任务').id);
  assert.equal((await get()).tasks[0].enabled,true);
  await confirm(propose('删除这个任务').id,false);
  const weekly = propose('每周五下午三点十五分整理周报');
  await confirm(weekly.id);
  assert.equal((await get()).tasks[1].cron,'15 15 * * 5');
  assert.equal(dots.propose('删除这个任务'),undefined);
  await confirm(propose('删除整理周报').id);
  assert.equal((await get()).tasks.length,1);
});

test('Dots validates cron and timezone and records errors for failed manual runs', async t => {
  const {post,get} = setup(t, async () => { throw Error('sensitive details'); });
  const input = {action:'create',title:'检查日志',prompt:'整理日志',cron:'0 12 * * 1',timezone:'UTC'};
  await post('task',{...input,timezone:'Invalid'},400);
  await post('task',{...input,cron:'* * * * * *'},400);
  await post('task',{...input,cron:'60 27 * * 9'},400);
  await post('task',{...input,prompt:''},400);
  await post('task',input);
  const id = (await get()).tasks[0].id;
  await post('task',{action:'pause',id});
  await post('task',{action:'run',id});
  const result = (await get()).tasks[0];
  assert.match(result.lastStatus,/失败/);
  assert.doesNotMatch(result.lastStatus,/sensitive/);
  assert.equal(result.enabled,false);
  await post('task',{action:'delete',id});
  await post('task',{action:'run',id},404);
});

test('Dots holds a single scheduled run, skips paused jobs, and persists occurrence before dispatch', async t => {
  t.mock.timers.enable({apis:['Date','setInterval'],now:Date.UTC(2026,0,1,8,59,50)});
  let release: () => void = () => {};
  const waiting = new Promise<void>(resolve => {release=resolve;});
  const events: string[] = [];
  const {post,get,dir} = setup(t, async text => {events.push(text); await waiting;});
  for (const title of ['A','B','C']) await post('task',{action:'create',title,prompt:'测试',cron:'0 9 * * *',timezone:'UTC'});
  const ids = (await get()).tasks.map((t:{id:string}) => t.id);
  await post('task',{action:'pause',id:ids[2]});
  t.mock.timers.tick(10000);
  await Promise.resolve();
  assert.deepEqual(events,['【定时任务】A\n测试']);
  assert.ok(JSON.parse(readFileSync(join(dir,'dots','config.json'),'utf8')).tasks[0].nextRun > Date.now());
  await post('task',{action:'run',id:ids[1]},409);
  t.mock.timers.tick(5000);
  await Promise.resolve();
  assert.equal(events.length,1);
  release();
  await new Promise(resolve=>setImmediate(resolve));
  t.mock.timers.tick(5000);
  await new Promise(resolve=>setImmediate(resolve));
  assert.deepEqual(events,['【定时任务】A\n测试','【定时任务】B\n测试']);
  assert.equal((await get()).tasks[0].lastStatus,'已完成');
  t.mock.timers.tick(60000);
  await Promise.resolve();
  assert.equal(events.length,2);
});

test('direct names are bounded, persist and leave schedule edits alone',async t=>{
  const {dots,dir}=setup(t);
  for(const prefix of ['改名叫','改名为','改名成','改名 ','把你的名字改成','把名字改为','将dot名字改成',
    '把Dot改名叫','把你自己改名叫','给你改名叫','给你改个名字叫','给你起个名字叫','给你取名叫',
    '以后叫你','你以后叫','从现在开始你叫','你就叫','你现在叫','你的新名字是','你的名字叫']){
    assert.equal(dots.extractRename(prefix+'「小云」吧！'),'小云',prefix);
  }
  for(const prefix of ['rename dot to','rename yourself to','change your name to','your name is now','call yourself'])
    assert.equal(dots.extractRename(prefix+' "Nova".'),'Nova');
  for(const text of ['把检查日志任务改成每天九点','改成每个工作日上午十点半','改名叫','改名叫小\n云','改名叫'+'云'.repeat(25)])
    assert.equal(dots.extractRename(text),undefined);
  assert.equal(dots.rename(' Nova '),'Nova');
  assert.match(dots.instructions(),/你当前的名字是：Nova/);
  const again=new Dots(dir,async()=>{});
  try {assert.equal(again.name,'Nova')} finally {again.close()}
});

test('polite rename requests may address Dot by its current name',t=>{
  const {dots}=setup(t);
  for(const text of ['帮我把你的名字改成小云','以后你就叫小云吧','请帮我给你起名叫小云','叫你小云',
    '你的名字改成小云','你的名字改为小云'])assert.equal(dots.extractRename(text),'小云',text);
  dots.rename('小云');
  for(const text of ['把小云的名字改成团子','把你的名字改成团子，好吗？','小云改名叫团子, 可以吗？'])
    assert.equal(dots.extractRename(text),'团子',text);
  assert.equal(dots.extractRename('把检查日志任务改成每天九点'),undefined);
  dots.rename('A.+');
  assert.equal(dots.extractRename('A.+改名叫团子'),'团子');
  assert.equal(dots.extractRename('ABC改名叫团子'),undefined);
});
