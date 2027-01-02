import {test,type TestContext} from 'node:test';
import assert from 'node:assert/strict';
import {mkdtemp,rm,mkdir,realpath,readFile,writeFile,access,truncate,link,symlink} from 'node:fs/promises';
import {tmpdir} from 'node:os';
import {join} from 'node:path';
import {randomUUID} from 'node:crypto';
import {DatabaseSync} from 'node:sqlite';
import {setTimeout as delay} from 'node:timers/promises';
import {createApp} from '../src/app.js';
import {Database,chat,message} from '../src/database.js';
import type {CodexEngine,RunInput} from '../src/types.js';

async function setup(t:TestContext,provider?:import('../src/push.js').Provider){
 const root=await realpath(await mkdtemp(join(tmpdir(),'dotchat-app-')));
 const project=join(root,'project');
 await mkdir(project);
 const runs:RunInput[]=[];
 let end=()=>{};
 let cancel=()=>{};
 const engine:CodexEngine={
   async run(input,emit){
     runs.push(input);
     emit({type:'thread',threadId:input.threadId??randomUUID()});
     emit({type:'delta',text:'第一段'});
     if(input.prompt==='审批')emit({type:'approval',id:'key',text:'测试'});
     await new Promise<void>((resolve,reject)=>{
       end=resolve;
       cancel=()=>reject(Object.assign(Error('取消'),{name:'AbortError'}));
     });
     emit({type:'delta',text:'完成'});
     emit({type:'diff',text:'+ one'});
   },
   async interrupt(){cancel()},async approve(){end()},async steer(){},close(){cancel()},
   async models(){return []},
   async history(){return [{id:'allowed',title:'导入',cwd:project},{id:'hidden',title:'隐藏',cwd:root}]},
   async read(id){assert.equal(id,'allowed');return [{role:'user',text:'导入测试'}]}
 };
 const {app,auth,turns}=await createApp(join(root,'data'),engine,[{id:'p',root:project,name:'项目',writable:true}],[],provider);
 t.after(async()=>{await app.close();await rm(root,{recursive:true,force:true})});
 await app.ready();
 const pair=await app.inject({method:'POST',url:'/pair',payload:{code:auth.issue()}});
 const headers={authorization:'Bearer '+pair.json().token};
 const get=(url:string)=>app.inject({url,headers});
 const post=(url:string,payload:object)=>app.inject({method:'POST',url,payload,headers});
 const send={id:randomUUID(),requestId:randomUUID(),text:'示例',projectId:'p',mode:'workspace-write'};
 return {get,post,app,headers,send,runs,turns,project,finish:()=>end()};
}
test('Dot opens a small recent window and pages back without dropping or duplicating messages',async t=>{
 const {turns,get,runs}=await setup(t);
 const ids=Array.from({length:67},(_,i)=>{
   const row=message(i%2?'assistant':'user',i===66?'长文📝'.repeat(12000):String(i));
   turns.db.put('dots',row);
   return row.id;
 });
 const recent=(await get('/messages?id=dots&limit=16')).json();
 assert.equal(recent.more,true);
 assert.equal(recent.historyRevision,0);
 assert.equal(recent.messages.at(-1).text,'长文📝'.repeat(12000));
 const older=(await get('/messages?id=dots&before='+recent.messages[0].id)).json();
 assert.equal(older.messages.length,50);
 assert.equal(older.more,true);
 const oldest=(await get('/messages?id=dots&limit=1&before='+older.messages[0].id)).json();
 assert.equal(oldest.more,false);
 assert.deepEqual([...oldest.messages,...older.messages,...recent.messages].map(m=>m.id),ids);
 assert.equal(recent.seq,older.seq);
 assert.equal(runs.length,0);
 for(const limit of ['-1','0','1.5','51','bad','16&limit=4']){
   assert.equal((await get('/messages?id=dots&limit='+limit)).statusCode,400);
 }
});
test('ordinary long answers coalesce tool bursts but deliver approvals and final text in order',async t=>{
 const {app,headers,get,post,turns,send}=await setup(t);
 const socket=await app.injectWS('/events',{headers});
 t.after(()=>socket.terminate());
 const chunk='长回复 👨‍👩‍👦\n'.repeat(2400);
 const frames:{type:string;message?:ReturnType<typeof message>;text?:string;chat?:{status:string}}[]=[];
 socket.on('message',raw=>{
   const frame=JSON.parse(raw.toString());
   if(frame.chatId===send.id)frames.push(frame);
 });
 let resume!:()=>void;
 const gate=new Promise<void>(resolve=>{resume=resolve});
 turns.engine.run=async(_,emit)=>{
   emit({type:'delta',text:chunk});
   for(let i=1;i<=32;i++){
     emit({type:'tool',text:'工具'+i});
     emit({type:'usage',text:i+' tokens'});
     emit({type:'diff',text:'+ '+i});
     emit({type:'delta',text:String(i)+' '});
   }
   emit({type:'approval',id:'ok',text:'接受？'});
   await gate;
   emit({type:'delta',text:chunk});
   emit({type:'tool',text:'完成'});
 };
 turns.engine.approve=async()=>resume();
 turns.engine.close=resume;
 assert.equal((await post('/send',send)).statusCode,200);
 await t.waitFor(()=>assert.ok(frames.some(f=>f.message?.approvals.length)));
 const row=frames.find(f=>f.message?.approvals.length)!.message!;
 assert.equal(row.tools.length,32);
 assert.equal(row.usage,'32 tokens');
 assert.equal(row.diff,'+ 32');
 const body=chunk+Array.from({length:32},(_,i)=>String(i+1)+' ').join('');
 assert.equal(row.text,body);
 assert.deepEqual((await get('/messages?id='+send.id+'&limit=2')).json().messages.at(-1),row);
 assert.equal((await post('/approve',{id:send.id,approvalId:'ok',allow:true})).statusCode,200);
 await t.waitFor(()=>assert.ok(frames.some(f=>f.chat?.status==='completed')));
 const snapshots=frames.filter(f=>f.message?.role==='assistant' && f.message.text);
 assert.ok(snapshots.length<=3,'a synchronous burst must not retransmit the entire reply per event');
 const final=snapshots.at(-1)!.message!;
 assert.equal(final.text,body+chunk);
 assert.equal(final.tools.at(-1),'完成');
 assert.deepEqual(final.approvals,[]);
 assert.deepEqual((await get('/messages?id='+send.id)).json().messages.at(-1),final);
});
test('reply branch uses only the chosen text prefix, not later replies or the original writable thread',async t=>{
 const {get,post,send,turns,runs,finish}=await setup(t);
 assert.equal((await post('/send',send)).statusCode,200);
 const first=turns.active.get(send.id)!;
 assert.equal((await post('/branch',{id:send.id,messageId:first.m.id})).statusCode,409);
 finish(); await first.completion;
 const later={...send,requestId:randomUUID(),text:'后续内容不可泄漏'};
 assert.equal((await post('/send',later)).statusCode,200);
 const second=turns.active.get(send.id)!;
 finish();await second.completion;
 assert.equal((await post('/branch',{id:send.id,messageId:send.requestId})).statusCode,400);
 assert.equal((await post('/branch',{id:'dots',messageId:first.m.id})).statusCode,400);
 const branch=await post('/branch',{id:send.id,messageId:first.m.id});
 assert.equal(branch.statusCode,200);
 const {id,mode,projectId}=branch.json();
 assert.notEqual(id,send.id);
 assert.equal(mode,'read-only');
 assert.equal(projectId,'p');
 const copy=(await get('/messages?id='+id)).json().messages;
 assert.equal(copy.length,2);
 assert.notEqual(copy[1].id,first.m.id);
 assert.equal(copy[1].text,'第一段完成');
 assert.equal(copy[1].diff,'');
 assert.equal((await post('/send',{id,projectId,requestId:randomUUID(),text:'继续'})).statusCode,200);
 assert.equal(runs[2].threadId,undefined);
 assert.match(runs[2].prompt,/第一段完成/);
 assert.doesNotMatch(runs[2].prompt,/后续内容不可泄漏/);
 assert.equal(runs[2].mode,'read-only');
 assert.ok(runs[2].prompt.endsWith('继续'));
 finish();await turns.active.get(id)!.completion;
 assert.equal((await get('/messages?id='+send.id)).json().messages.length,4);
});
test('failed uploads can retry, and deleting a chat preserves the referenced project files',async t=>{
 const {post,send,turns,runs,project,finish}=await setup(t);
 const file=join(project,'example.txt');
 await writeFile(file,'source');
 const photo={name:'image.jpg',data:Buffer.from('mock').toString('base64')};
 const ref={name:'example.txt',path:'example.txt'};
 const rejected=await post('/send',{...send,attachments:[photo,{name:'bad',path:'../test'}]});
 assert.equal(rejected.statusCode,403);
 const moved=await post('/send',{...send,attachments:[photo,{name:'gone',path:'missing.txt'}]});
 assert.equal(moved.statusCode,404);
 assert.equal(turns.db.get(send.id),undefined);
 assert.equal(turns.db.receipt(send.requestId),undefined);
 const accepted=await post('/send',{...send,attachments:[photo,ref]});
 assert.equal(accepted.statusCode,200);
 assert.equal(await readFile(runs[0].images[0],'utf8'),'mock');
 assert.match(runs[0].prompt,/example\.txt/);
 finish();
 await turns.active.get(send.id)?.completion;
 assert.equal((await post('/chat',{id:send.id,delete:true})).statusCode,200);
 assert.equal(await readFile(file,'utf8'),'source');
 await assert.rejects(access(runs[0].images[0]));
});
test('authenticated streaming, disconnect, idempotence, resume and stop',async t=>{
 const {get,post,app,headers,send,runs,finish}=await setup(t);
 await assert.rejects(app.injectWS('/events'),/401/);
 const socket=await app.injectWS('/events',{headers});
 const frames:string[]=[];
 socket.on('message',data=>frames.push(JSON.parse(data.toString()).type));
 assert.equal((await post('/send',send)).statusCode,200);
 await delay(20);
 assert.ok(frames.includes('delta'));
 const last=(await get('/messages?id='+send.id)).json().messages.at(-1);
 assert.equal((await post('/steer',{id:send.id,messageId:randomUUID(),text:'stale'})).statusCode,409);
 assert.equal((await post('/steer',{id:send.id,messageId:last.id,text:'补充说明'})).statusCode,200);
 assert.match((await get('/messages?id='+send.id)).json().messages.at(-1).tools[0],/补充说明/);
 socket.terminate();
 assert.equal((await post('/send',send)).statusCode,200);
 assert.equal((await post('/send',{...send,id:randomUUID(),requestId:randomUUID()})).statusCode,409);
 assert.equal(runs.length,1);
 finish();
 await delay(10);
 const page=(await get('/messages?id='+send.id)).json();
 assert.equal(page.messages.length,2);
 assert.equal(page.messages[1].text,'第一段完成');
 assert.equal(page.messages[1].diff,'+ one');
 assert.equal((await post('/send',{...send,requestId:randomUUID()})).statusCode,200);
 assert.ok(runs[1].threadId);
 await post('/stop',{id:send.id});
 assert.equal((await get('/search?q='+encodeURIComponent('第一段'))).json()[0].status,'stopped');
 await post('/logout',{});
 assert.equal((await get('/state')).statusCode,401);
});
test('approval snapshot, project access and history filtering',async t=>{
 const {get,post,send}=await setup(t);
 assert.equal((await post('/send',{...send,projectId:'missing'})).statusCode,403);
 assert.equal((await post('/send',{...send,text:'审批'})).statusCode,200);
 const page=(await get('/messages?id='+send.id)).json();
 assert.equal(page.messages[1].approvals[0].id,'key');
 const accept={id:send.id,approvalId:'key',allow:true};
 assert.equal((await post('/approve',accept)).statusCode,200);
 assert.equal((await post('/approve',accept)).statusCode,409);
 assert.equal((await get('/history')).json().length,1);
 assert.equal((await post('/import',{id:'hidden'})).statusCode,403);
 const imported=(await post('/import',{id:'allowed'})).json();
 assert.equal(imported.projectId,'p');
 assert.equal((await get('/messages?id='+imported.id)).json().messages[0].text,'导入测试');
});
test('Dots memory confirmed in chat skips model, protected Dots deletion',async t=>{
 const {post,get,runs}=await setup(t);
 const response=await post('/send',{id:'dots',text:'记住我喜欢蓝色',requestId:randomUUID()});
 assert.equal(response.statusCode,200);
 const {id}=JSON.parse((await get('/messages?id=dots')).json().messages[1].proposal);
 assert.equal(runs.length,0);
 assert.equal((await post('/dots/confirm',{id,accept:true})).statusCode,200);
 assert.match((await get('/dots')).json().memory,/蓝色/);
 const {revision}=(await get('/dots')).json();
 assert.equal((await post('/dots/forget',{revision:revision-1})).statusCode,409);
 assert.equal((await post('/dots/forget',{revision})).statusCode,200);
 assert.equal((await get('/dots')).json().memory,'');
 assert.equal((await get('/messages?id=dots')).json().messages.length,2);
 assert.equal((await post('/chat',{id:'dots',delete:true})).statusCode,400);
});
test('restart clears stale approval and page cursors do not duplicate rows',async t=>{
 const dir=await mkdtemp(join(tmpdir(),'dotchat-pager-'));
 t.after(()=>rm(dir,{recursive:true,force:true}));
 let db=new Database(dir);
 const c=chat(randomUUID(),'分页');
 c.status='approval';
 db.save(c);
 for(let i=0;i<53;i++)db.put(c.id,message('assistant',String(i)));
 db.close();
 db=new Database(dir);
 const page=db.page(c.id);
 assert.equal(page.messages.length,50);
 assert.equal(db.get(c.id)?.status,'interrupted');
 assert.deepEqual(db.page(c.id,page.messages[0].id).messages.map(m=>m.text),['0','1','2']);
 db.close();
});

function barrier() {
 let resolve!:()=>void;
 const promise=new Promise<void>(yes=>{resolve=yes});
 return {resolve,promise};
}
test('parallel HTTPS sends share one acceptance, even before WSS and during upload',async t=>{
 const {get,post,send,turns,runs,finish}=await setup(t);
 const original=turns.prepare.bind(turns);
 const started=barrier();
 const release=barrier();
 let preparations=0;
 turns.prepare=async (...args)=>{
   preparations++;
   started.resolve();
   await release.promise;
   return original(...args);
 };
 const photo={name:'image.png',data:Buffer.from('mock').toString('base64')};
 const payload={...send,attachments:[photo]};
 const submitting=post('/send',payload).then(response=>response.statusCode);
 await started.promise;
 try{
   assert.equal((await get('/state')).json().chats.length,1);
   assert.equal((await post('/send',{...payload,text:'changed'})).statusCode,422);
   assert.equal((await post('/send',{...payload,id:randomUUID()})).statusCode,422);
   assert.equal((await post('/send',{...payload,requestId:randomUUID()})).statusCode,409);
   const duplicate=post('/send',{attachments:[{data:photo.data,name:photo.name}],...send,
     requestId:send.requestId.toUpperCase()}).then(response=>response.statusCode);
   await new Promise<void>(resolve=>setImmediate(resolve));
   release.resolve();
   assert.deepEqual(await Promise.all([submitting,duplicate]),[200,200]);
 }finally{release.resolve()}
 assert.equal(preparations,1);
 assert.equal(runs.length,1);
 assert.equal(await readFile(runs[0].images[0],'utf8'),'mock');
 const seq=(await get('/state')).json().seq;
 assert.deepEqual((await post('/send',payload)).json(),{ok:true});
 assert.equal((await get('/state')).json().seq,seq);
 const page=(await get('/messages?id='+send.id)).json();
 assert.equal(page.seq,seq);
 assert.equal(page.messages.length,2);
 assert.equal(page.messages[0].id,send.requestId);
 for(const replacement of [
   {model:'other'},{effort:'persistent'},{mode:'read-only'},{projectId:''},
   {attachments:[{...photo,data:Buffer.from('more').toString('base64')}]},
   {attachments:[{...photo,name:'different.png'}]},{id:randomUUID()},
 ])assert.equal((await post('/send',{...payload,...replacement})).statusCode,422);
 finish();
 await turns.active.get(send.id)!.completion;
 assert.equal((await post('/send',{...payload,requestId:page.messages[1].id})).statusCode,422);
 assert.equal((await post('/chat',{id:send.id,delete:true})).statusCode,200);
 await assert.rejects(access(runs[0].images[0]));
 assert.equal((await post('/send',payload)).statusCode,200);
 assert.equal((await get('/state')).json().chats.length,1);
 assert.equal(preparations,1);
 assert.equal(runs.length,1);
});

test('a retry replaces only an uncommitted partial upload left by a crash',async t=>{
 const {post,send,turns,runs,finish}=await setup(t);
 const folder=join(turns.dir,'uploads',send.id,send.requestId,'0');
 await mkdir(folder,{recursive:true});
 const path=join(folder,'example.jpg');
 await writeFile(path,'partial');
 const payload={...send,attachments:[{name:'example.jpg',data:Buffer.from('complete').toString('base64')}]};
 assert.equal((await post('/send',payload)).statusCode,200);
 assert.equal(await readFile(path,'utf8'),'complete');
 finish();await turns.active.get(send.id)!.completion;
 assert.equal((await post('/send',payload)).statusCode,200);
 assert.equal(await readFile(path,'utf8'),'complete');
 assert.equal(runs.length,1);
});

test('a scoped stop can overtake an upload, never interrupts a later turn',async t=>{
 const {get,post,send,turns,runs,finish}=await setup(t);
 const stop={id:send.id,requestId:send.requestId};
 assert.equal((await post('/stop',stop)).statusCode,200);
 assert.equal((await post('/send',send)).statusCode,410);
 assert.equal((await post('/stop',{...stop,id:randomUUID()})).statusCode,422);
 const original=turns.prepare.bind(turns);
 const started=barrier();
 const release=barrier();
 turns.prepare=async (...args)=>{
   const input=await original(...args);
   started.resolve();
   await release.promise;
   return input;
 };
 const uploading={...send,requestId:randomUUID(),attachments:[{name:'pic.jpg',data:'eA=='}]};
 const sending=post('/send',uploading).then(response=>response.statusCode);
 await started.promise;
 try{
   assert.equal((await post('/stop',{id:randomUUID(),requestId:uploading.requestId})).statusCode,422);
   assert.equal((await post('/stop',{id:send.id,requestId:uploading.requestId})).statusCode,200);
 }finally{release.resolve()}
 assert.equal(await sending,410);
 await assert.rejects(access(join(turns.dir,'uploads',send.id,uploading.requestId)));
 assert.equal((await get('/state')).json().chats.length,1);
 assert.equal(runs.length,0);
 const next={...send,requestId:randomUUID()};
 assert.equal((await post('/send',next)).statusCode,200);
 const first=turns.active.get(send.id)!;
 finish();await first.completion;
 const latest={...send,requestId:randomUUID()};
 assert.equal((await post('/send',latest)).statusCode,200);
 assert.equal((await post('/stop',{id:send.id,requestId:next.requestId})).statusCode,200);
 assert.equal(turns.active.get(send.id)?.runId,latest.requestId);
 assert.equal((await post('/stop',{id:send.id,requestId:latest.requestId})).statusCode,200);
 assert.equal(turns.db.get(send.id)?.status,'stopped');
 assert.equal((await post('/send',latest)).statusCode,200);
 assert.equal(runs.length,2);
});

test('v1.1 requests survive migration, restart, cancelled submissions and deletion',async t=>{
 const root=await mkdtemp(join(tmpdir(),'dotchat-migrate-'));
 const legacy={id:randomUUID(),requestId:randomUUID(),text:'legacy'};
 const original=new DatabaseSync(join(root,'chat.sqlite'));
 original.exec('CREATE TABLE requests(id TEXT PRIMARY KEY,chat TEXT NOT NULL)');
 original.prepare('INSERT INTO requests VALUES(?,?)').run(legacy.requestId,legacy.id);
 original.close();
 let calls=0;
 const engine:CodexEngine={
   async run(_,emit){calls++;emit({type:'delta',text:'ok'})},async models(){return []},
   async interrupt(){},async approve(){},async steer(){},async history(){return []},async read(){return []},close(){}
 };
 let service=await createApp(root,engine);
 t.after(async()=>{await service.app.close();await rm(root,{recursive:true,force:true,maxRetries:3})});
 const pair=await service.app.inject({method:'POST',url:'/pair',payload:{code:service.auth.issue()}});
 const headers={authorization:'Bearer '+pair.json().token};
 const post=(url:string,payload:object)=>service.app.inject({method:'POST',url,headers,payload});
 const current={id:randomUUID(),requestId:randomUUID(),text:'new'};
 const cancelled={id:randomUUID(),requestId:randomUUID(),text:'cancelled'};
 assert.equal((await post('/send',legacy)).statusCode,200);
 assert.equal((await post('/send',current)).statusCode,200);
 await service.turns.active.get(current.id)?.completion;
 assert.equal((await post('/stop',cancelled)).statusCode,200);
 assert.equal(calls,1);
 await service.app.close();
 service=await createApp(root,engine);
 assert.equal((await post('/send',current)).statusCode,200);
 assert.equal((await post('/send',{...current,text:'changed'})).statusCode,422);
 assert.equal((await post('/send',cancelled)).statusCode,410);
 assert.equal((await post('/send',legacy)).statusCode,200);
 assert.equal(service.turns.db.page(current.id).messages.length,2);
 assert.equal((await post('/chat',{id:current.id,delete:true})).statusCode,200);
 await service.app.close();
 service=await createApp(root,engine);
 assert.equal((await post('/send',current)).statusCode,200);
 assert.equal(service.turns.db.list().length,1);
 assert.equal(calls,1);
});

test('Dot tracks send and first text times and deletes one message without replay',async t=>{
 const {post,get,turns,app,headers,runs,finish}=await setup(t);
 const profile=(await get('/dots')).json();
 assert.equal((await post('/dots/profile',{...profile,timezone:'America/New_York'})).statusCode,200);
 assert.equal((await get('/state')).json().chats[0].timezone,'America/New_York');
 const payload={id:'dots',requestId:randomUUID(),sentAt:Date.now()-600000,text:'你好'};
 const remove=(messageId:string)=>post('/dots/message/delete',{messageId});
 const socket=await app.injectWS('/events',{headers});
 const deleted:string[]=[];
 socket.on('message',data=>{
   const frame=JSON.parse(data.toString());
   if(frame.type==='messageDeleted')deleted.push(frame.messageId);
 });
 try{
   assert.equal((await post('/send',payload)).statusCode,200);
   const active=turns.active.get('dots')!;
   const [user,reply]=turns.db.page('dots').messages;
   assert.equal(user.created,payload.sentAt);
   assert.ok(reply.created-user.created>=600000);
   assert.equal(reply.replyTo,user.id);
   assert.equal((await remove(user.id)).statusCode,409);
   finish(); await active.completion;
   assert.equal(turns.db.getMessage('dots',reply.id)?.created,reply.created);
   assert.equal((await remove(user.id)).statusCode,200);
   assert.equal((await remove(user.id)).statusCode,200);
   assert.equal((await post('/send',payload)).statusCode,200);
   assert.equal(runs.length,1);
   const page=(await get('/messages?id=dots')).json();
   assert.equal(page.historyRevision,1);
   assert.equal(page.messages.length,1);
   assert.equal(page.messages[0].id,reply.id);
   assert.equal((await remove(reply.id)).statusCode,200);
   assert.equal(turns.db.page('dots').messages.length,0);
   await t.waitFor(()=>assert.deepEqual(deleted,[user.id,reply.id]));
 }finally{socket.terminate()}
});

test('Dot deletion is scoped, removes individual uploads and expires pending proposals',async t=>{
 const {post,get,turns,send}=await setup(t);
 const remove=(messageId:string)=>post('/dots/message/delete',{messageId});
 const other=chat(send.id,'其他会话');
 turns.db.save(other);
 turns.db.put(other.id,message('user','保留',send.requestId));
 assert.equal((await remove(send.requestId)).statusCode,200);
 assert.equal(turns.db.getMessage(other.id,send.requestId)?.text,'保留');
 assert.equal((await remove('../')).statusCode,400);
 const id='dots',requestId=randomUUID(),assistantId=randomUUID();
 const sentAt=Date.now()-900000,repliedAt=sentAt+600000;
 const payload={id,requestId,assistantId,prompt:'海边',image,attachments:[image],sentAt,repliedAt};
 assert.equal((await post('/image-message',payload)).statusCode,200);
 assert.deepEqual(turns.db.page(id).messages.map(row=>row.created),[sentAt,repliedAt]);
 assert.equal((await remove(assistantId)).statusCode,200);
 await assert.rejects(access(join(turns.dir,'uploads',id,assistantId)));
 assert.equal((await get('/upload?chatId=dots&index=0&messageId='+requestId)).statusCode,200);
 assert.equal((await post('/send',{id,requestId:randomUUID(),text:'记住我喜欢蓝色'})).statusCode,200);
 const card=turns.db.page(id).messages.at(-1)!;
 const proposal=JSON.parse(card.proposal!);
 assert.equal((await remove(card.id)).statusCode,200);
 assert.equal((await post('/dots/confirm',{id:proposal.id,accept:true})).statusCode,410);
});

test('Dot pushes once after completion, respects opt-out and logout',async t=>{
 const calls:string[]=[];
 const topic='org.example.test',token='ab'.repeat(32);
 const {post,turns,finish,app}=await setup(t,{topic,environment:'sandbox',async send(value){calls.push(value);return 200}});
 const payload={id:'dots',requestId:randomUUID(),text:'你好'};
 const push={enabled:true,topic,token};
 assert.equal((await app.inject({method:'POST',url:'/dots/push',payload:push})).statusCode,401);
 assert.equal((await post('/dots/push',{...push,topic:'other'})).statusCode,409);
 assert.equal((await post('/dots/push',push)).statusCode,200);
 await post('/send',payload);
 assert.equal(calls.length,0);
 finish();await turns.active.get('dots')!.completion;
 await post('/send',payload);
 assert.deepEqual(calls,[token]);
 assert.equal((await post('/dots/push',{enabled:false})).statusCode,200);
 await post('/send',{...payload,text:'以后我叫你小星',requestId:randomUUID()});
 assert.equal(turns.dots.name,'小星');
 assert.equal(turns.dots.extractRename('你叫什么名字'),undefined);
 assert.equal(calls.length,1);
 await post('/dots/push',push);
 await post('/logout',{});
 await turns.submit({...payload,requestId:randomUUID(),text:'以后叫你小云'});
 assert.equal(calls.length,1);
});

test('Dot rename in chat, profile, header and split model output',async t=>{
 const {post,get,runs,turns}=await setup(t);
 const send=(text:string)=>post('/send',{id:'dots',text,requestId:randomUUID()});
 assert.equal((await send('以后叫你小云')).statusCode,200);
 assert.equal(runs.length,0);
 assert.equal(turns.db.get('dots')?.title,'小云');
 const profile=(await get('/dots')).json();
 assert.equal(profile.name,'小云');
 assert.equal((await post('/dots/profile',{...profile,name:'Nova'})).statusCode,200);
 assert.equal(turns.db.get('dots')?.title,'Nova');
 assert.equal((await post('/chat',{id:'dots',title:'Star'})).statusCode,200);
 assert.equal((await get('/dots')).json().name,'Star');
 for(const change of [{archived:true},{delete:true},{title:'x'.repeat(25)},{title:'x\ny'}])
   assert.equal((await post('/chat',{id:'dots',...change})).statusCode,400);
 turns.engine.run=async(_,emit)=>{
   for(const text of ['好呀\n[','[DOT_','NAME:云朵]]']){
     emit({type:'delta',text});
     turns.active.get('dots')!.flush();
     assert.doesNotMatch(turns.db.page('dots').messages.at(-1)!.text,/\[/);
   }
 };
 assert.equal((await send('给自己想个新名字吧')).statusCode,200);
 await turns.active.get('dots')?.completion;
 assert.equal(turns.db.get('dots')?.title,'云朵');
 assert.equal(turns.db.page('dots').messages.at(-1)?.text,'好呀');
});

test('image metadata and private uploads are scoped to chat, message and index',async t=>{
 const {post,get,send,app,turns,finish}=await setup(t);
 const bytes=Buffer.from('photo');
 const name='照片.JPG';
 const attachments=[{name:'notes.txt',data:'YQ=='},{name,data:bytes.toString('base64')}];
 assert.equal((await post('/send',{...send,attachments})).statusCode,200);
 finish();await turns.active.get(send.id)?.completion;
 const row=turns.db.getMessage(send.id,send.requestId)!;
 assert.deepEqual(row.files,['notes.txt',name]);
 assert.deepEqual(row.media,[{index:1,name,kind:'image'}]);
 const url='/upload?chatId='+send.id+'&messageId='+send.requestId+'&index=1';
 assert.equal((await app.inject({url})).statusCode,401);
 const result=await get(url);
 assert.equal(result.statusCode,200);
 assert.equal(result.headers['content-type'],'image/jpeg');
 assert.equal(result.headers['x-content-type-options'],'nosniff');
 assert.deepEqual(result.rawPayload,bytes);
 assert.equal((await get(url.replace(send.id,'dots'))).statusCode,404);
 assert.equal((await get(url+'2')).statusCode,400);
 assert.equal((await get(url+'&path=..%2Fsecret')).statusCode,400);
 delete row.media;
 turns.db.put(send.id,row);
 assert.equal((await get(url)).statusCode,200);
 row.files[1]='../0/notes.txt';
 turns.db.put(send.id,row);
 assert.equal((await get(url)).statusCode,404);
});

const image={name:'生成.png',data:'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='};

test('first Codex turn sees uploaded and project references, generated image and then current images',async t=>{
 const {post,send,turns,project,runs,finish}=await setup(t);
 const {id,projectId}=send;
 const requestId=randomUUID(),assistantId=randomUUID();
 const attachments=[{name:'note.txt',data:'YQ=='},{...image,name:'参考.png'},{name:'天空.png',path:'sky.png'}];
 await writeFile(join(project,'sky.png'),Buffer.from(image.data,'base64'));
 const payload={id,projectId,requestId,assistantId,prompt:'按参考图画一片云',attachments,image};
 assert.equal((await post('/image-message',payload)).statusCode,200);
 assert.equal(runs.length,0);
 const text='比较刚生成的图片和这张新图';
 assert.equal((await post('/send',{...send,text,attachments:[{...image,name:'新图.png'}]})).statusCode,200);
 const root=join(turns.dir,'uploads',id);
 const input=runs[0];
 assert.equal(input.threadId,undefined);
 assert.deepEqual(input.images,[
   join(root,requestId,'1','参考.png'),join(project,'sky.png'),
   join(root,assistantId,'0',image.name),join(root,send.requestId,'0','新图.png')
 ]);
 assert.match(input.prompt,/按参考图画一片云.*参考图：第 1 张（参考\.png）、第 2 张（天空\.png）/);
 assert.match(input.prompt,/"role":"assistant".*生成图：第 3 张（生成\.png）/);
 assert.match(input.prompt,/当前消息新附图片：第 4 张/);
 assert.ok(input.prompt.endsWith('当前用户的新请求：\n'+text));
 assert.doesNotMatch(input.prompt,/note\.txt/);
 finish();await turns.active.get(id)!.completion;
});

test('resumed thread receives consecutive image turns once and stops at the previous Codex reply',async t=>{
 const {post,send,turns,runs,finish}=await setup(t);
 const {id,projectId}=send;
 assert.equal((await post('/send',{...send,attachments:[image]})).statusCode,200);
 finish();await turns.active.get(id)!.completion;
 const thread=turns.db.thread(id);
 assert.ok(thread);
 const paths:string[]=[];
 for(const prompt of ['画一朵云','再画一轮月亮'+'。'.repeat(50000)]){
   const payload={id,projectId,requestId:randomUUID(),prompt,image};
   const response=await post('/image-message',payload);
   assert.equal(response.statusCode,200);
   paths.push(join(turns.dir,'uploads',id,response.json().assistantId,'0',image.name));
 }
 const followUp={...send,requestId:randomUUID(),text:'你能看到上面两张图片吗？'};
 assert.equal((await post('/send',followUp)).statusCode,200);
 assert.equal(runs[1].threadId,thread);
 assert.deepEqual(runs[1].images,paths);
 assert.match(runs[1].prompt,/画一朵云.*生成图：第 1 张.*再画一轮月亮.*生成图：第 2 张/);
 assert.ok(runs[1].prompt.length<49000);
 assert.doesNotMatch(runs[1].prompt,/示例|第一段完成/);
 assert.ok(runs[1].prompt.endsWith('当前用户的新请求：\n'+followUp.text));
 finish();await turns.active.get(id)!.completion;
 assert.equal((await post('/send',{...send,requestId:randomUUID(),text:'继续'})).statusCode,200);
 assert.equal(runs[2].threadId,thread);
 assert.deepEqual(runs[2].images,[]);
 assert.equal(runs[2].prompt,'继续');
 finish();await turns.active.get(id)!.completion;
});

test('Dot without a thread sees only trailing image turns, excluding earlier local commands',async t=>{
 const {post,turns,runs,finish}=await setup(t);
 const id='dots',requestId=randomUUID(),assistantId=randomUUID();
 assert.equal((await post('/send',{id,requestId:randomUUID(),text:'以后叫你小云'})).statusCode,200);
 const payload={id,requestId,assistantId,prompt:'画一片海',attachments:[{...image,name:'海岸.png'}],image};
 assert.equal((await post('/image-message',payload)).statusCode,200);
 assert.equal((await post('/send',{id,requestId:randomUUID(),text:'图里有什么？'})).statusCode,200);
 const root=join(turns.dir,'uploads',id);
 assert.equal(runs[0].threadId,undefined);
 assert.deepEqual(runs[0].images,[join(root,requestId,'0','海岸.png'),join(root,assistantId,'0',image.name)]);
 assert.match(runs[0].prompt,/画一片海.*参考图：第 1 张.*生成图：第 2 张/);
 assert.doesNotMatch(runs[0].prompt,/以后叫你小云/);
 finish();await turns.active.get(id)!.completion;
});

test('history keeps the latest six valid images, skipping missing and oversized uploads',async t=>{
 const {post,send,turns,runs,finish}=await setup(t);
 const {id,projectId}=send;
 const requestId=randomUUID(),assistantId=randomUUID();
 const attachments=Array.from({length:8},(_,i)=>({...image,name:i+'.png'}));
 const payload={id,projectId,requestId,assistantId,prompt:'合成一张图片',attachments,image};
 assert.equal((await post('/image-message',payload)).statusCode,200);
 const root=join(turns.dir,'uploads',id);
 const path=(i:number)=>join(root,requestId,String(i),attachments[i].name);
 await rm(path(6));
 await truncate(path(5),12*1024*1024+1);
 assert.equal((await post('/send',{...send,attachments:[image]})).statusCode,200);
 assert.deepEqual(runs[0].images,[
   ...[1,2,3,4,7].map(path),join(root,assistantId,'0',image.name),join(root,send.requestId,'0',image.name)
 ]);
 assert.match(runs[0].prompt,/第 1 张（1\.png）.*第 5 张（7\.png）.*生成图：第 6 张/);
 assert.match(runs[0].prompt,/当前消息新附图片：第 7 张/);
 assert.doesNotMatch(runs[0].prompt,/[056]\.png/);
 finish();await turns.active.get(id)!.completion;
});

test('unsafe history links, filenames and mismatched project references are never attached',async t=>{
 const {post,send,turns,project,runs,finish}=await setup(t);
 const {id,projectId}=send;
 const requestId=randomUUID(),assistantId=randomUUID();
 const attachments=[image,image,{name:'sky.png',path:'sky.png'}];
 await writeFile(join(project,'sky.png'),'sky');
 const payload={id,projectId,requestId,assistantId,prompt:'画一片天空',attachments,image};
 assert.equal((await post('/image-message',payload)).statusCode,200);
 const root=join(turns.dir,'uploads',id);
 await link(join(root,requestId,'0',image.name),join(project,'link.png'));
 const user=turns.db.getMessage(id,requestId)!;
 user.media![1].name='../1/'+image.name;
 user.media![2].projectId='other';
 turns.db.put(id,user);
 const folder=join(root,assistantId,'0');
 await rm(folder,{recursive:true});
 await writeFile(join(project,image.name),'outside uploads');
 await symlink(project,folder,process.platform==='win32'?'junction':'dir');
 assert.equal((await post('/send',send)).statusCode,200);
 assert.deepEqual(runs[0].images,[]);
 assert.match(runs[0].prompt,/画一片天空.*生成图未附上/);
 finish();await turns.active.get(id)!.completion;
});

test('switching projects does not carry prior image turns into a new Codex workspace',async t=>{
 const {post,send,turns,runs,finish}=await setup(t);
 const {id}=send;
 assert.equal((await post('/image-message',{id,requestId:randomUUID(),prompt:'画一片海',image})).statusCode,200);
 assert.equal((await post('/send',send)).statusCode,200);
 assert.deepEqual(runs[0].images,[]);
 assert.equal(runs[0].prompt,send.text);
 finish();await turns.active.get(id)!.completion;
});

test('image messages persist and broadcast one completed pair with private uploads and no Codex call',async t=>{
 const {app,headers,post,get,send,runs,turns,project}=await setup(t);
 const {id,requestId}=send;
 const assistantId=randomUUID();
 const prompt='🌙'.repeat(36)+' 蓝色夜空';
 const attachments=[{name:'note.txt',data:'YQ=='},{name:'参考.jpg',path:'sky.jpg'},image];
 await writeFile(join(project,'sky.jpg'),'sky');
 const payload={id,requestId,assistantId,prompt:' '+prompt+' ',model:' image-model ',projectId:'p',attachments,image};
 assert.equal((await app.inject({method:'POST',url:'/image-message',payload})).statusCode,401);
 const socket=await app.injectWS('/events',{headers});
 const frames:{type:string;chatId:string;seq:number;chat?:unknown;message?:unknown}[]=[];
 socket.on('message',data=>{
   const frame=JSON.parse(data.toString());
   if(frame.type!=='ready')frames.push(frame);
 });
 try{
   const response=await post('/image-message',payload);
   assert.equal(response.statusCode,200);
   assert.deepEqual(response.json(),{ok:true,assistantId});
   const header=turns.db.get(id)!;
   assert.equal(header.title,'🌙'.repeat(36));
   assert.equal(header.projectId,'p');
   assert.equal(header.status,'completed');
   assert.equal(turns.db.thread(id),null);
   const page=(await get('/messages?id='+id)).json();
   assert.equal(page.messages.length,2);
   const [user,assistant]=page.messages;
   assert.deepEqual([user.id,user.role,user.text],[requestId,'user',prompt]);
   assert.deepEqual(user.files,attachments.map(a=>a.name));
   assert.deepEqual(user.media,[
     {index:1,name:'参考.jpg',kind:'image',projectId:'p',path:'sky.jpg'},
     {index:2,name:image.name,kind:'image'}
   ]);
   assert.deepEqual([assistant.id,assistant.role,assistant.text,assistant.model],[assistantId,'assistant','','image-model']);
   assert.deepEqual(assistant.files,[image.name]);
   assert.deepEqual(assistant.media,[{index:0,name:image.name,kind:'image'}]);
   await t.waitFor(()=>assert.equal(frames.length,3));
   assert.deepEqual(frames,[
     {seq:page.seq-2,type:'chat',chatId:id,chat:header},
     {seq:page.seq-1,type:'message',chatId:id,message:user},
     {seq:page.seq,type:'message',chatId:id,message:assistant}
   ]);
   const upload=(messageId:string,index:number)=>get('/upload?chatId='+id+'&messageId='+messageId+'&index='+index);
   const file=await upload(assistantId,0);
   assert.equal(file.statusCode,200);
   assert.equal(file.headers['content-type'],'image/png');
   assert.deepEqual(file.rawPayload,Buffer.from(image.data,'base64'));
   assert.deepEqual((await upload(requestId,2)).rawPayload,file.rawPayload);
   assert.equal((await upload(requestId,1)).statusCode,404);
   const replay=await post('/image-message',{...payload,requestId:requestId.toUpperCase()});
   assert.equal(replay.statusCode,200);
   assert.deepEqual(replay.json(),response.json());
   for(const change of [{prompt:'不同'},{id:'dots'},{image:{...image,data:'eA=='}},{attachments:[]},
     {requestId:randomUUID(),assistantId:assistantId.toUpperCase()}]){
     assert.equal((await post('/image-message',{...payload,...change})).statusCode,422);
   }
   assert.deepEqual((await get('/messages?id='+id)).json(),page);
   assert.equal(runs.length,0);
 }finally{socket.terminate()}
});

test('concurrent image deliveries keep Dot’s name and thread and replay while a later turn is busy',async t=>{
 const {post,turns,runs,finish}=await setup(t);
 const id='dots',requestId=randomUUID(),thread=randomUUID();
 assert.equal((await post('/chat',{id,title:'小云'})).statusCode,200);
 turns.db.link(id,thread);
 const payload={id,requestId,prompt:'以后叫你星星',image};
 const [first,replay]=await Promise.all([post('/image-message',payload),post('/image-message',payload)]);
 assert.equal(first.statusCode,200);
 assert.equal(replay.statusCode,200);
 const rows=turns.db.page(id).messages;
 assert.equal(rows.length,2);
 assert.equal(rows[1].model,undefined);
 assert.deepEqual(first.json(),{ok:true,assistantId:rows[1].id});
 assert.deepEqual(replay.json(),first.json());
 assert.equal(turns.db.get(id)?.title,'小云');
 assert.equal(turns.db.thread(id),thread);
 assert.equal(runs.length,0);
 assert.equal((await post('/send',{id,requestId:randomUUID(),text:'继续'})).statusCode,200);
 const active=turns.active.get(id)!;
 assert.equal(runs[0].threadId,thread);
 assert.deepEqual(runs[0].images,[join(turns.dir,'uploads',id,rows[1].id,'0',image.name)]);
 assert.equal((await post('/image-message',{...payload,requestId:randomUUID()})).statusCode,409);
 assert.deepEqual((await post('/image-message',payload)).json(),first.json());
 finish();await active.completion;
});

test('invalid and cancelled image messages leave no accepted rows or partial files',async t=>{
 const {post,turns,send,project}=await setup(t);
 const {id,requestId}=send;
 const assistantId=randomUUID();
 const payload={id,requestId,assistantId,prompt:'画一朵云',image,attachments:[image]};
 for(const change of [{assistantId:requestId.toUpperCase()},{prompt:' '},{image:{...image,name:'../bad.png'}},
   {image:{...image,name:'file.svg'}},{image:{...image,name:'.hidden.jpg'}},{image:{...image,name:'海'.repeat(84)+'.png'}},
   {image:{...image,data:''}},{image:{...image,data:'aA'}},{image:{...image,path:'stray'}},
   {attachments:[{...image,path:'x.png'}]},{attachments:[{...image,data:'!!!'}]},{attachments:Array(13).fill(image)}]){
   assert.equal((await post('/image-message',{...payload,...change})).statusCode,400);
 }
 assert.equal((await post('/image-message',{...payload,projectId:'p',attachments:[image,{name:'x',path:'../x'}]})).statusCode,403);
 const ref={name:'large.jpg',path:'large.jpg'};
 await writeFile(join(project,ref.path),'');
 await truncate(join(project,ref.path),12*1024*1024);
 assert.equal((await post('/image-message',{...payload,projectId:'p',attachments:[image,ref]})).statusCode,413);
 assert.equal(turns.db.get(id),undefined);
 assert.equal(turns.db.receipt(requestId),undefined);
 for(const key of [requestId,assistantId])await assert.rejects(access(join(turns.dir,'uploads',id,key)));
 assert.equal((await post('/stop',{id,requestId})).statusCode,200);
 assert.equal((await post('/image-message',payload)).statusCode,410);
 assert.equal(turns.db.get(id),undefined);
});

test('image transaction failure removes both uploads and replay after deletion does not restore them',async t=>{
 const {post,get,turns,send}=await setup(t);
 const {id,requestId}=send;
 const assistantId=randomUUID();
 const payload={id,requestId,assistantId,prompt:'一朵云',image,attachments:[image]};
 const root=join(turns.dir,'uploads',id);
 const put=turns.db.put.bind(turns.db);
 turns.db.put=(chatId,m)=>{
   if(m.id===assistantId)throw Error('failed to store reply');
   put(chatId,m);
 };
 try{
   assert.equal((await post('/image-message',payload)).statusCode,500);
 }finally{turns.db.put=put}
 assert.equal(turns.db.get(id),undefined);
 assert.equal(turns.db.receipt(requestId),undefined);
 assert.equal(turns.db.hasMessage(requestId),false);
 assert.equal((await get('/state')).json().seq,0);
 for(const key of [requestId,assistantId])await assert.rejects(access(join(root,key)));
 const partial=join(root,assistantId,'0');
 await mkdir(partial,{recursive:true});
 await writeFile(join(partial,image.name),'partial');
 assert.equal((await post('/image-message',payload)).statusCode,200);
 assert.deepEqual(await readFile(join(partial,image.name)),Buffer.from(image.data,'base64'));
 assert.equal((await post('/chat',{id,delete:true})).statusCode,200);
 assert.deepEqual((await post('/image-message',payload)).json(),{ok:true,assistantId});
 assert.equal(turns.db.get(id),undefined);
 await assert.rejects(access(root));
});

test('an in-flight image reserves both IDs and a scoped stop cancels the pair before commit',async t=>{
 const {post,turns,send,runs}=await setup(t);
 const {id,requestId}=send;
 const assistantId=randomUUID();
 const payload={id,requestId,assistantId,prompt:'海面',image};
 const stored=barrier(),release=barrier();
 const store=turns.storeAttachments.bind(turns);
 turns.storeAttachments=async(...args)=>{
   const result=await store(...args);
   if(args[1]===assistantId){
     stored.resolve();
     await release.promise;
   }
   return result;
 };
 const sending=post('/image-message',payload).then(r=>r.statusCode);
 try{
   await Promise.race([stored.promise,sending.then(status=>assert.fail('upload ended early with '+status))]);
   assert.equal((await post('/send',{...send,requestId:randomUUID()})).statusCode,409);
   assert.equal((await post('/send',{...send,id:randomUUID(),requestId:assistantId.toUpperCase()})).statusCode,422);
   assert.equal((await post('/stop',{id,requestId:assistantId})).statusCode,422);
   assert.equal((await post('/stop',{id,requestId})).statusCode,200);
 }finally{release.resolve()}
 assert.equal(await sending,410);
 assert.equal(turns.db.get(id),undefined);
 assert.equal(turns.busy(id),false);
 assert.equal(runs.length,0);
 await assert.rejects(access(join(turns.dir,'uploads',id,assistantId)));
});

test('explicit connector is scoped to this request, not replayed chat context', async t => {
 const {post,send,turns,runs,finish}=await setup(t);
 const mention='[$Calendar](app://calendar)';
 for(const text of [mention+' 查找日程','上一条用了 '+mention,'继续']) {
   assert.equal((await post('/send',{...send,requestId:randomUUID(),text})).statusCode,200);
   const active=turns.active.get(send.id)!;
   finish();
   await active.completion;
   turns.db.link(send.id,null);
 }
 assert.deepEqual(runs[0]!.connector,{id:'calendar',name:'Calendar'});
 assert.equal(runs[1]!.connector,undefined);
 assert.equal(runs[2]!.connector,undefined);
 assert.ok(runs[2]!.prompt.includes(mention));
});
