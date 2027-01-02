import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Database, message } from '../src/database.js';
import { DotBrowser } from '../src/browser.js';
import { SiteSession } from '../src/browserSession.js';
import type { BrowserPlan } from '../src/browserRules.js';

// The Linux runner supplies its sandboxed Chrome. Only page responses are
// synthetic. Navigation, the rendered DOM, screenshots, saved state, target
// matching, the click and the SQLite records use the production implementation.
test('Chromium: restore consent, follow a visible link, check in and preview once', {
  skip: !process.env.DOTCHAT_TEST_CHROME, timeout: 90_000
}, async t=>{
  const root=await mkdtemp(join(tmpdir(),'dotchat-chrome-'));
  const db=new Database(root);
  const host='example.org';
  const url='https://'+host+'/';
  const config={hosts:new Set([host]),resources:new Set<string>(),executable:process.env.DOTCHAT_TEST_CHROME};
  const service=new DotBrowser(root,db,config);
  const login=new SiteSession(config,host,true);
  t.after(async()=>{
    await login.close();
    await service.close();
    db.close();
    await rm(root,{recursive:true,force:true});
  });

  const navigate=SiteSession.prototype.navigate;
  const prepared=new WeakSet<SiteSession>();
  t.mock.method(SiteSession.prototype,'navigate',async function(this:SiteSession,address:string) {
    if(!prepared.has(this)){
      prepared.add(this);
      await this.page.route('**/*',async route=>{
        const request=route.request();
        if(request.method()!=='GET' || ![url,url+'events'].includes(request.url())) {
          await route.abort();
          return;
        }
        const body=request.url()===url
          ? '<a href="/events">活动中心</a>'
          : '<button hidden onclick="this.replaceWith(\'签到成功\')">每日签到</button>'+
            '<script>if(localStorage.getItem("demo")==="ok")document.querySelector("button").hidden=false</script>';
        await route.fulfill({contentType:'text/html; charset=utf-8',
          body:'<!doctype html><html><head><title>活动</title></head><body>'+body+'</body></html>'});
      });
    }
    await navigate.call(this,address);
  });
  await login.start(url);
  await login.page.evaluate(()=>localStorage.setItem('demo','ok'));
  await service.accounts.save(host,login.context,undefined,true);
  await login.close();
  const accountId=service.accounts.info(host)!.id;
  const run=async (plan:BrowserPlan)=>{
    const reply=message('assistant','');
    db.put('dots',reply);
    const result=await service.run(plan,{messageId:reply.id,timezone:'Asia/Shanghai',
      signal:AbortSignal.timeout(35_000),onVisit:()=>{}});
    const visits=service.history.list(reply.id).items;
    return {result,visits};
  };
  const opened=await run({action:'open',url});
  assert.equal(opened.result.status,'已打开',opened.result.text);
  assert.deepEqual(opened.visits[0].links,[{title:'活动中心',url:url+'events'}]);
  const plan:BrowserPlan={action:'checkin',url,accountId,via:'活动中心'};
  const {result,visits}=await run(plan);
  assert.equal(result.status,'签到成功',result.text);
  assert.deepEqual(visits.map(item=>item.status),['签到成功','点击前','已打开']);
  assert.match(visits[0].excerpt,/签到成功/);
  assert.equal(visits[0].links,undefined);
  const jpeg=service.history.preview(visits[0].id);
  assert.ok(jpeg && jpeg.length>500 && jpeg.readUInt16BE()===0xffd8);
  const retry=await run(plan);
  assert.equal(retry.result.status,'已避免重复点击',retry.result.text);
});
