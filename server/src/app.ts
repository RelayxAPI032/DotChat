import Fastify from 'fastify';
import ws from '@fastify/websocket';
import type {WebSocket} from 'ws';
import {mkdirSync, realpathSync, statSync, rmSync} from 'node:fs';
import {lstat,realpath,open} from 'node:fs/promises';
import {constants} from 'node:fs';
import {extname,resolve,sep, isAbsolute, parse} from 'node:path';
import {createHash,randomUUID} from 'node:crypto';
import {z} from 'zod';
import {Auth} from './auth.js';
import {registerPush,type Provider} from './push.js';
import {Database,chat,message} from './database.js';
import {fileRoutes,type Project} from './files.js';
import {libraryRoutes} from './library.js';
import {Titles} from './titles.js';
import {Turns,idSchema,fail,attachmentSchema,attachedMessage} from './turns.js';
import {planSchema} from './browserRules.js';
import type {CodexEngine} from './types.js';
import {effortFallback,picker} from './models.js';

const imageMessageSchema=z.strictObject({
  id:idSchema,requestId:z.uuid(),assistantId:z.uuid().optional(),
  sentAt:z.number().int().positive().optional(),repliedAt:z.number().int().positive().optional(),
  prompt:z.string().trim().min(1).max(150000),model:z.string().trim().max(180).default(''),
  projectId:z.string().max(128).default(''),
  attachments:z.array(attachmentSchema.strict()).max(12).default([]),
  image:z.strictObject({
    name:attachmentSchema.shape.name.refine(name=>!name.startsWith('.')&&!/\p{Cc}/u.test(name)&&/^\.(png|jpe?g|webp|gif)$/i.test(extname(name))),
    data:z.string().min(1)
  })
}).refine(s=>s.requestId.toLowerCase()!==s.assistantId?.toLowerCase());

export async function createApp(dataDir:string,engine:CodexEngine,config:unknown=[],models:string[]=[],provider?:Provider){
  const fallback = effortFallback(process.env.DOTCHAT_MODEL_EFFORTS);
  mkdirSync(dataDir,{recursive:true,mode:0o700});
  const dir=realpathSync(dataDir);
  const roots=new Set([dir]), ids=new Set<string>();
  const projects:Project[]=z.array(z.object({id:z.string().min(1).max(128),name:z.string().min(1),
    root:z.string().refine(isAbsolute),writable:z.boolean().default(false)})).parse(config);
  for(const p of projects){
    p.root=realpathSync(p.root);
    if(!statSync(p.root).isDirectory()||p.root===parse(p.root).root||ids.has(p.id)||
      [...roots].some(r=>r===p.root||r.startsWith(p.root+sep)||p.root.startsWith(r+sep)))throw Error('项目目录不可重叠或包含应用数据，项目 ID 必须唯一');
    roots.add(p.root); ids.add(p.id);
  }
  const app=Fastify({bodyLimit:18*1024*1024});
  const auth=new Auth(dir);
  const db=new Database(dir);
  auth.register(app);
  await app.register(ws,{options:{maxPayload:1024}});
  app.setErrorHandler((err:Error & {statusCode?:number},_,reply)=>{
    if(err instanceof z.ZodError)return reply.code(400).send({message:'请求参数有误，请检查消息和附件'});
    const code=err.statusCode??500;
    reply.code(code).send({message:code>=500?'服务暂时不可用，请检查服务器配置':err.message});
  });
  let seq=0;
  const clients=new Map<WebSocket,string>();
  function push(event:object) {
    const packet=JSON.stringify({...event,seq:++seq});
    for(const [client,bearer] of clients){
      if(!auth.valid(bearer))client.close(1008);
      else if(client.bufferedAmount>4*1024*1024)client.terminate();
      else if(client.readyState===1)client.send(packet);
    }
  }
  const notify=registerPush(app,auth,provider);
  const turns=new Turns(dir,db,engine,projects,push,notify);
  const titles=new Titles(turns);
  turns.titleNewChat=id=>titles.add(id);
  turns.browser.routes(app,()=>{
    if(turns.busy('dots'))fail(409,'请先结束当前对话再清空记录。');
    const dot=db.get('dots')!;
    db.transaction(()=>{
      turns.browser.history.clear();
      db.db.prepare("UPDATE messages SET content=json_remove(content,'$.browser') WHERE chat='dots' AND json_type(content,'$.browser') IS NOT NULL").run();
      dot.historyRevision=(dot.historyRevision??0)+1;
      db.save(dot);
    });
    push({type:'browserCleared',chatId:'dots',historyRevision:dot.historyRevision});
  },id=>turns.dots.pauseAccount(id));
  const heartbeat=setInterval(()=>{
    for(const [client,bearer] of clients){
      if(!auth.valid(bearer))client.close(1008);
      else if(client.readyState===1)client.ping();
    }
  },20000);
  heartbeat.unref();
  app.get('/events',{websocket:true},(client,req)=>{
    clients.set(client,req.headers.authorization!);
    client.on('close',()=>clients.delete(client));
    client.send(JSON.stringify({type:'ready',seq}));
  });
  app.addHook('onClose',async()=>{clearInterval(heartbeat);titles.stop();await turns.close()});
  const ok={ok:true};
  app.get('/health',async()=>ok);
  app.get('/state',async()=>({projects:projects.map(({id,name,writable})=>({id,name,writable})),chats:db.list(),seq}));
  // Foreground refreshes and reconnects can arrive together. Share only the
  // catalog lookup, never a turn process, approvals or project state.
  let pendingModels:ReturnType<CodexEngine['models']>|undefined;
  app.get('/models',async()=>{
    pendingModels ??= engine.models().finally(()=>{pendingModels=undefined});
    const catalog = await pendingModels.catch(error=>{
      if(!models.length && !fallback.size)throw error;
      return [];
    });
    return picker(catalog,models,fallback);
  });
  let pendingApps:ReturnType<NonNullable<CodexEngine['apps']>>|undefined;
  app.get('/plugins',async(_,reply)=>{
    reply.header('Cache-Control','private, no-store');
    if(!engine.apps)return reply.code(501).send({message:'服务器上的 Codex 不支持插件目录。'});
    try{
      pendingApps??=engine.apps().finally(()=>{pendingApps=undefined});
      return await pendingApps;
    }catch{
      return reply.code(503).send({message:'无法读取插件目录，请检查服务器上的 Codex 版本和连接。'});
    }
  });
  app.get('/search',async req=>db.list(z.object({q:z.string().max(150)}).parse(req.query).q));
  app.get('/messages',async req=>{
    const {id,before,limit}=z.object({
      id:idSchema,before:z.string().optional(),limit:z.coerce.number().int().min(1).max(50).default(50)
    }).parse(req.query);
    turns.active.get(id)?.flush();
    const page=db.page(id,before,limit);
    if(id==='dots') {
      const references=page.messages.some(row=>row.browser) ? turns.browser.history.references() : undefined;
      for(const row of page.messages){
        row.tools=[];
        row.diff='';
        row.usage='';
        if(row.browser)row.browser=references?.get(row.id);
      }
    }
    return {...page,seq,historyRevision:id==='dots' ? db.get(id)?.historyRevision??0 : undefined};
  });
  app.post('/dots/message/delete',async req=>{
    const {messageId}=z.strictObject({messageId:z.uuid()}).parse(req.body);
    if(turns.busy('dots'))fail(409,'请等 Dot 本轮对话结束后再删除');
    const row=db.getMessage('dots',messageId);
    if(!row)return ok;
    if(row.proposal)turns.dots.discardPendingProposal(row.proposal);
    const revision=db.removeDotMessage(row);
    push({type:'messageDeleted',chatId:'dots',messageId,historyRevision:revision});
    // Only the private upload directory belongs to the message. Project
    // attachments are references and must never be removed from the project.
    if(row.files.length){
      const folder=resolve(dir,'uploads','dots',messageId);
      try {
        if(realpathSync(folder)===folder)rmSync(folder,{recursive:true,force:true});
      } catch(error) {
        if((error as NodeJS.ErrnoException).code!=='ENOENT')console.error('Dot 消息附件清理失败');
      }
    }
    return ok;
  });
  app.get('/upload',async(req,reply)=>{
    const {chatId,messageId,index}=z.object({
      chatId:idSchema,messageId:z.uuid(),index:z.coerce.number().int().min(0).max(11)
    }).strict().parse(req.query);
    const row=db.getMessage(chatId,messageId)??fail(404,'附件不存在');
    const media=row.media?.find(item=>item.index===index);
    const name=media?.name??row.files[index];
    if(media?.path||!name||name==='.'||name==='..'||/[\\/:\x00]/.test(name))fail(404,'附件不存在');
    const root=resolve(dir,'uploads');
    const file=resolve(root,chatId,messageId,String(index),name);
    const unavailable=()=>fail(404,'附件不存在');
    if(!file.startsWith(root+sep)||await realpath(file).catch(unavailable)!==file)unavailable();
    const info=await lstat(file).catch(unavailable);
    if(!info.isFile()||info.nlink!==1||info.size>12*1024*1024)unavailable();
    const handle=await open(file,constants.O_RDONLY|constants.O_NOFOLLOW).catch(unavailable);
    try {
      const actual=await handle.stat();
      if(actual.dev!==info.dev||actual.ino!==info.ino||actual.nlink!==1||actual.size!==info.size)unavailable();
      const types:Record<string,string>={'.jpg':'jpeg','.jpeg':'jpeg','.png':'png','.gif':'gif',
        '.webp':'webp','.heic':'heic','.heif':'heif'};
      const type=types[extname(name).toLowerCase()];
      return reply.type(type?'image/'+type:'application/octet-stream')
        .header('Cache-Control','private, max-age=86400').header('X-Content-Type-Options','nosniff')
        .send(await handle.readFile());
    } finally { await handle.close(); }
  });
  app.post('/send',async req=>{await turns.submit(req.body);return ok});
  app.post('/dots/browser/run',{bodyLimit:8192},async req=>{
    const {requestId,plan}=z.strictObject({requestId:z.uuid(),plan:planSchema}).parse(req.body);
    await turns.submitBrowser(requestId,plan);
    return ok;
  });
  // Two independent 12 MiB allowances expand to 32 MiB of base64 plus JSON.
  app.post('/image-message',{bodyLimit:34*1024*1024},async req=>{
    const s=imageMessageSchema.parse(req.body);
    const {id,requestId,prompt,model,projectId,attachments,image}=s;
    const assistantId=s.assistantId??randomUUID();
    const digest=createHash('sha256').update(JSON.stringify([
      id,prompt,model,projectId,attachments,image.name,image.data
    ])).digest('hex');
    const accepted=await turns.reserve({...s,assistantId},digest,async project=>{
      const uploads=attachments.some(a=>a.data!=null)?[requestId,assistantId]:[assistantId];
      const {c,user,assistant,fresh}=await turns.withUploads(id,uploads,async()=>{
        await turns.storeAttachments(id,requestId,attachments,project);
        await turns.storeAttachments(id,assistantId,[image]);
        if(turns.closed)fail(503,'服务正在关闭');
        const user=attachedMessage('user',prompt,requestId,attachments,projectId);
        const assistant=attachedMessage('assistant','',assistantId,[image]);
        if(model)assistant.model=model;
        const previous=db.get(id);
        const c=previous??{...chat(id,Array.from(prompt).slice(0,36).join('')),projectId};
        if(id==='dots'){
          c.title=turns.dots.name;
          c.timezone=turns.dots.timezone;
          assistant.replyTo=user.id;
          if(s.sentAt)user.created=Math.min(s.sentAt,user.created);
          if(s.repliedAt)assistant.created=Math.max(user.created,Math.min(s.repliedAt,assistant.created));
        }
        Object.assign(c,{status:'completed',updated:Date.now(),archived:false});
        db.transaction(()=>{
          if(db.receipt(requestId)?.cancelled)fail(410,'此消息已取消');
          db.claim(user.id,id,digest);
          db.save(c);
          db.put(id,user);
          db.put(id,assistant);
        });
        return {c,user,assistant,fresh:!previous};
      });
      push({type:'chat',chatId:id,chat:c});
      for(const msg of [user,assistant])push({type:'message',chatId:id,message:msg});
      if(fresh)titles.add(id);
      titles.add(id,assistant.id);
      return {assistantId};
    });
    if(accepted.assistantId)return {...ok,assistantId:accepted.assistantId};
    // The pair was inserted together and can be older than the latest page.
    // A deleted chat retains only its receipt and must stay deleted.
    const existing=db.db.prepare('SELECT id FROM messages WHERE chat=? AND seq=(SELECT seq+1 FROM messages WHERE id=? COLLATE NOCASE AND chat=?)')
      .get(id,requestId,id);
    return {...ok,assistantId:existing?.id??assistantId};
  });
  app.post('/branch',async req=>{
    const {id,messageId}=z.object({id:idSchema,messageId:z.string().min(1).max(128)}).parse(req.body);
    const source=db.get(id)??fail(404,'找不到原对话');
    const history=db.through(id,messageId);
    const last=history.at(-1);
    if(!last||last.role!=='assistant'||!last.text)fail(400,'请选择包含文字的回复');
    if(turns.busy(id))fail(409,'请在本轮结束后创建分支');
    const next={...chat(randomUUID(),('分支 · '+source.title).slice(0,120)),projectId:source.projectId,
      model:source.model,effort:source.effort};
    if(next.projectId)turns.project(next.projectId);
    db.transaction(()=>{
      db.save(next);
      for(const entry of history){
        if(!entry.text)continue;
        db.put(next.id,{...message(entry.role,entry.text),created:entry.created,model:entry.model});
      }
    });
    push({type:'chat',chatId:next.id,chat:next});
    return next;
  });
  app.post('/steer',async req=>{
    const {id,text,messageId}=z.object({id:idSchema,text:z.string().trim().min(1).max(4000),messageId:z.uuid()}).parse(req.body);
    const active=turns.active.get(id);
    if(!active||active.browser||active.m.id!==messageId||active.c.status!=='running')fail(409,'任务已变化或不支持追加指令');
    try{await engine.steer(active.runId,text)}
    catch{fail(409,'暂时无法追加指令，请检查任务进度和 Codex 版本')}
    if(id!=='dots')active.m.tools=[...active.m.tools.slice(-39),'已追加指令\n'+text];
    if(db.get(id))turns.snapshot(active);
    return ok;
  });
  app.post('/stop',async req=>{
    const {id,requestId}=z.object({id:idSchema,requestId:z.uuid().optional()}).parse(req.body);
    await turns.stop(id,requestId);
    return ok;
  });
  app.post('/approve',async req=>{
    const {id,approvalId,allow}=z.object({id:idSchema,approvalId:z.string(),allow:z.boolean()}).parse(req.body);
    await turns.approve(id,approvalId,allow);
    return ok;
  });
  app.post('/chat',async req=>{
    const {id,delete:remove,...fields}=z.object({id:idSchema,title:z.string().trim().min(1).max(180).optional(),pinned:z.boolean().optional(),
      archived:z.boolean().optional(),delete:z.boolean().optional(),projectId:z.string().optional()}).parse(req.body);
    const c=db.get(id)??fail(404,'对话不存在');
    if(turns.busy(id))fail(409,'请等本轮对话结束后再操作');
    if(id==='dots'&&(remove||fields.archived))fail(400,'Dots 为固定对话');
    if(remove){
      // idSchema validates a UUID. Never delete chat.projectId or any configured workspace.
      rmSync(resolve(dir,'uploads',id),{recursive:true,force:true});
      db.remove(id);
      push({type:'delete',chatId:id});
      return ok;
    }
    if(fields.projectId!=null&&fields.projectId!==c.projectId)turns.project(fields.projectId);
    if(id==='dots'&&fields.title)fields.title=turns.dots.rename((req.body as {title:string}).title);
    if(fields.projectId!=null&&fields.projectId!==c.projectId){
      db.link(id,null);c.mode='read-only';
    }
    if(fields.title && id!=='dots') c.titleSource='manual';
    Object.assign(c,fields);
    turns.header(c);
    return ok;
  });
  async function history(){
    return (await engine.history()).flatMap(t=>{
      const p=projects.find(p=>p.root===resolve(t.cwd));
      return p?[{id:t.id,title:t.title,projectId:p.id}]:[];
    });
  }
  app.get('/history',history);
  app.post('/import',async req=>{
    const {id}=z.object({id:z.string().min(1)}).parse(req.body);
    const t=(await history()).find(t=>t.id===id)??fail(403,'会话未授权或正在运行');
    const found=db.findThread(id);
    if(found)return db.get(found);
    const rows=await engine.read(id);
    const existing=db.findThread(id);
    if(existing)return db.get(existing);
    const c={...chat(randomUUID(),t.title),projectId:t.projectId};
    db.transaction(()=>{
      db.save(c);db.link(c.id,id);
      for(const r of rows)db.put(c.id,message(r.role,r.text));
    });
    push({type:'chat',chatId:c.id,chat:c});
    return c;
  });
  turns.dots.routes(app,()=>{
    if(turns.busy('dots')) fail(409,'请等待 Dots 本轮对话结束');
    db.resetDotContext();
  },name=>{
    const c=turns.active.get('dots')?.c??db.get('dots')!;
    c.title=name;
    turns.header(c);
  });
  fileRoutes(app,projects);
  libraryRoutes(app,db,dir,projects);
  titles.routes(app);
  return {app,auth,turns};
}
