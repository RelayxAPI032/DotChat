import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { Database, message } from '../src/database.js';
import { DotBrowser } from '../src/browser.js';
import { SiteSession } from '../src/browserSession.js';
import type { BrowserPlan } from '../src/browserRules.js';

// A self-contained, fictional public page for the Chromium → iOS screenshot
// check. Never export a capture of the signed-in context or a network page.
const publicFixture = `<meta name="viewport" content="width=device-width,initial-scale=1">
  <style>
    *{box-sizing:border-box} body{margin:0;color:#132d33;background:#f9f7ed;font:16px Arial,sans-serif}
    header{display:flex;justify-content:space-between;padding:16px 20px;font-size:12px;letter-spacing:2px}
    section{padding:20px;background:#cce8e0;position:relative;overflow:hidden;isolation:isolate}
    section:after{content:"";position:absolute;z-index:-1;width:135px;height:135px;border:25px solid #e8663e;
      border-radius:50%;right:-28px;top:-12px;box-shadow:0 0 0 15px #f9f7ed,0 0 0 39px #194c55}
    h1{font:bold 45px/.93 Georgia,serif;margin:0 0 12px}p{line-height:1.5;margin:9px 0}
    article{padding:22px 20px}h2{font:29px/1.1 Georgia,serif;margin:0 0 24px}
    h3{font-size:17px;margin:0 0 8px}small{letter-spacing:1px}hr{border:none;border-top:1px solid #a4b8b6;margin:20px 0}
    a{color:#164e5a}
  </style>
  <header><b>OPEN STUDIO</b><span>WEEKEND</span></header>
  <section><h1>City in<br>Focus</h1><small>PHOTO EXHIBITION</small></section>
  <article><h2>Saturday programme</h2>
    <h3>10:00 &nbsp; City in Focus</h3><p>See the city through the eyes of local photographers. Reservations are now open.</p>
    <hr><h3>14:00 &nbsp; A closer look</h3><p>A guided nature walk and an afternoon of field sketches. A few places remain.</p>
    <hr><a href="/events" aria-label="活动中心">All events</a>
  </article>`;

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
          ? publicFixture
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
  assert.deepEqual(opened.visits[0].links,[{title:'All events',url:url+'events'}]);
  const preview=service.history.preview(opened.visits[0].id);
  assert.ok(preview && preview.length>500 && preview.readUInt16BE()===0xffd8);
  if(process.env.DOTCHAT_TEST_PREVIEW==='true' && process.env.RUNNER_TEMP) {
    await writeFile(join(process.env.RUNNER_TEMP,'dotchat-public-fixture.jpg'),preview,{flag:'wx',mode:0o600});
  }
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
