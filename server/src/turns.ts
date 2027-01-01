import { createHash, randomUUID } from 'node:crypto';
import { access, constants, lstat, mkdir, writeFile, stat, realpath, rm, rmdir } from 'node:fs/promises';
import { join, sep } from 'node:path';
import { z } from 'zod';
import { chat, message, Database, type Chat, type Message, type MessageMedia } from './database.js';
import { Dots } from './dots.js';
import { resolveFile, type Project } from './files.js';
import type { CodexEngine, RunInput, EngineEvent } from './types.js';

export const idSchema = z.union([z.uuid(), z.literal('dots')]);
export const attachmentSchema = z.object({
  name:z.string().min(1).max(180).regex(/^[^\\/:*\x00-\x1f]+$/).refine(n=>n!=='.'&&n!=='..'&&Buffer.byteLength(n)<=255),
  path:z.string().min(1).optional(),data:z.string().optional()
});
const sendSchema = z.object({
  id:idSchema, requestId:z.uuid(), text:z.string().max(150000).default(''),
  sentAt:z.number().int().positive().optional(),
  projectId:z.string().max(128).default(''), model:z.string().max(180).default(''),
  effort:z.string().max(32).default(''), mode:z.enum(['read-only','workspace-write']).default('read-only'),
  attachments:z.array(attachmentSchema).max(12).default([])
});
type Send = z.infer<typeof sendSchema>;
const maxAttachmentBytes=12*1024*1024;
const imageFile=/\.(png|jpe?g|gif|webp|heic|heif)$/i;
const maxHistoryImages=6;
export function attachedMessage(role:string,text:string,id:string,attachments:Send['attachments'],projectId='') {
  const m=message(role,text,id);
  m.files=attachments.map(a=>a.name);
  m.media=attachments.flatMap((a,index)=>imageFile.test(a.path??a.name)
    ? [{index,name:a.name,kind:'image' as const,...(a.path?{projectId,path:a.path}:{})}] : []);
  // Non-image project references have no uploaded copy. Retain their original
  // project even if the conversation later switches workspaces.
  const refs=attachments.flatMap((a,index)=>a.path&&!imageFile.test(a.path)?[{index,projectId,path:a.path}]:[]);
  if(refs.length)m.projectFiles=refs;
  return m;
}
function trailingImageTurns(history:Message[]) {
  let start=history.length;
  while(start>0) {
    const reply=history[start-1];
    if(reply.role!=='assistant'||reply.text||!reply.media?.length)break;
    start--;
    if(history[start-1]?.role!=='user'||(reply.replyTo&&history[start-1].id!==reply.replyTo))break;
    start--;
  }
  return history.slice(start);
}
type ContextRow={role:string;text:string;images?:string};
function historyContext(rows:ContextRow[]) {
  const limit=48000;
  if(!rows.some(row=>row.images))return JSON.stringify(rows).slice(-limit);
  // Shorten long messages before serialization so every attached image keeps
  // its role and ordinal, even if a later prompt alone exceeds the budget.
  let cap=limit,context:string;
  do {
    context=JSON.stringify(rows.map(row=>row.text.length<=cap?row:{...row,text:row.text.slice(0,cap)+'…'}));
    cap=Math.floor(cap/2);
  }while(context.length>limit&&cap>0);
  return context;
}
function fingerprint(s:Send) {
  // Fixed field order, independent of Swift's JSON key order. Keep only the
  // digest in the receipt so deleting a chat doesn't retain text or uploads.
  const hash=createHash('sha256').update(JSON.stringify([s.id,s.text,s.model,s.effort,s.mode,s.projectId]));
  for(const a of s.attachments) {
    hash.update(JSON.stringify([a.name,a.path,a.data?.length]));
    if(a.data)hash.update(a.data);
  }
  return hash.digest('hex');
}
export function fail(statusCode:number, reason:string):never {
  throw Object.assign(Error(reason),{statusCode});
}
type Active = { c:Chat; m:Message; runId:string; completion?:Promise<void>; flush:()=>void };
type Acceptance = {completion?:Promise<void>;assistantId?:string};
type Submission = Pick<Send,'id'|'requestId'|'projectId'> & {mode?:Send['mode'];assistantId?:string};
export class Turns {
  titleNewChat?:(id:string)=>void;
  active = new Map<string,Active>();
  private preparing = new Map<string,{projectId:string;requestId:string;assistantId?:string;fingerprint:string;accepted:Promise<Acceptance>}>();
  dots:Dots;
  closed=false;
  constructor(readonly dir:string,readonly db:Database,readonly engine:CodexEngine,
      readonly projects:Project[],readonly push:(event:object)=>void,private readonly notify:()=>void=()=>{}) {
    const dot=db.get('dots')!;
    this.dots = new Dots(dir, async prompt=>{
      const c = this.db.get('dots')!;
      await this.submit({...c,requestId:randomUUID(),text:prompt,mode:'read-only'},true);
    },dot.title);
    if(dot.title!==this.dots.name||dot.timezone!==this.dots.timezone)
      db.save({...dot,title:this.dots.name,timezone:this.dots.timezone});
  }
  project(id:string) {
    if(!id) return;
    return this.projects.find(p=>p.id===id) ?? fail(403,'项目未授权');
  }
  busy(id:string) { return this.active.has(id)||this.preparing.has(id); }
  async stop(id:string,requestId?:string) {
    const run=this.active.get(id);
    if(!requestId) {
      if(run)await this.engine.interrupt(run.runId);
      else if(this.busy(id))fail(409,'附件处理中，请稍后重试');
      return;
    }
    const key=requestId.toLowerCase();
    // Cancellation may reach the server before a slow HTTPS upload. Do not
    // create a chat, and never target a different turn in the same thread.
    this.db.transaction(()=>{
      const known=this.db.receipt(key);
      if(known) {
        if(known.chat!==id)fail(422,'请求标识与会话不匹配');
        return;
      }
      const pending=[...this.preparing].find(([,entry])=>entry.requestId===key);
      if((pending && pending[0]!==id)||this.db.hasMessage(key)||
        [...this.preparing.values()].some(item=>item.assistantId===key))fail(422,'请求标识已使用');
      this.db.claim(requestId,id,null);
    });
    if(run?.runId.toLowerCase()===key)await this.engine.interrupt(run.runId);
  }
  // Only call after reserving the IDs. A crash before the SQLite commit can
  // leave partial uploads behind, which a retry must be able to replace.
  async withUploads<T>(id:string,messageIds:string[],commit:()=>Promise<T>):Promise<T> {
    if(!messageIds.length)return commit();
    const uploads=join(this.dir,'uploads'),root=join(uploads,id);
    for(const dir of [uploads,root]){
      await mkdir(dir,{recursive:true,mode:0o700});
      if(await realpath(dir)!==dir)fail(403,'上传目录无效');
    }
    const folders=messageIds.map(key=>join(root,key));
    const clear=async()=>{
      for(const folder of folders)await rm(folder,{recursive:true,force:true});
    };
    await clear();
    try { return await commit(); }
    catch(error) {
      await clear();
      await rmdir(root).catch(()=>{}); // Keep other messages' uploads.
      throw error;
    }
  }
  async storeAttachments(id:string,messageId:string,attachments:Send['attachments'],project?:Project) {
    if(project && await realpath(project.root).catch(()=>undefined)!==project.root) fail(403,'项目目录已更改或不可访问');
    let total=0;
    const images:string[]=[], refs:string[]=[];
    for(const [index,a] of attachments.entries()){
      if((a.path==null)===(a.data==null)) fail(400,'附件内容无效');
      let file:string;
      if(a.path){
        if(!project) fail(400,'请先选择项目');
        try {
          file=await resolveFile(project,a.path);
          total+=(await stat(file)).size;
          if(total>maxAttachmentBytes) fail(413,'附件合计超过 12 MiB');
        } catch(error) {
          switch((error as NodeJS.ErrnoException)?.code) {
            case 'ENOENT':fail(404,'服务器附件已移走，请重新选择');
            case 'EACCES':case 'EPERM':case 'ELOOP':case 'ENOTDIR':
              fail(403,'无法访问服务器附件，请重新选择');
            default:throw error;
          }
        }
      }else{
        if(a.data!.length>maxAttachmentBytes*4/3)fail(413,'附件合计超过 12 MiB');
        const bytes=Buffer.from(a.data!,'base64');
        if(bytes.toString('base64')!==a.data) fail(400,'附件编码错误');
        total+=bytes.length;
        if(total>maxAttachmentBytes) fail(413,'附件合计超过 12 MiB');
        const folder=join(this.dir,'uploads',id,messageId,String(index));
        await mkdir(folder,{recursive:true,mode:0o700});
        file=join(folder,a.name);
        await writeFile(file,bytes,{mode:0o600,flag:'wx'});
      }
      if(imageFile.test(file)) images.push(file);
      else refs.push(file);
    }
    return {images,refs};
  }
  private async historyImage(id:string,messageId:string,media:MessageMedia,project?:Project) {
    if(media.kind!=='image'||!imageFile.test(media.path??media.name))return;
    let file:string;
    if(media.path!=null) {
      if(!project||media.projectId!==project.id)return;
      file=await resolveFile(project,media.path);
    }else{
      if(!attachmentSchema.shape.name.safeParse(media.name).success||
        !Number.isInteger(media.index)||media.index<0||media.index>11)return;
      const root=join(this.dir,'uploads',id);
      file=join(root,messageId,String(media.index),media.name);
      if(!file.startsWith(root+sep)||await realpath(file)!==file)return;
      const info=await lstat(file);
      if(!info.isFile()||info.nlink!==1||info.size>maxAttachmentBytes)return;
    }
    await access(file,constants.R_OK);
    return file;
  }
  async prepare(s:Send,project?:Project):Promise<RunInput> {
    const cwd=project?.root??join(this.dir,'work',s.id);
    if(!project) await mkdir(cwd,{recursive:true,mode:0o700});
    const {images,refs}=await this.storeAttachments(s.id,s.requestId,s.attachments,project);
    let prompt=(s.text.trim()||'请查看附件')+(refs.length?'\n\n附件路径：'+JSON.stringify(refs):'');
    const existingChat=this.db.get(s.id),thread=this.db.thread(s.id);
    const sameProject=!existingChat||existingChat.projectId===s.projectId;
    const history=sameProject?this.db.through(s.id):[];
    // Image generation bypasses Codex. Resumed threads and Dot only need the
    // consecutive image turns since the last ordinary reply.
    const fullHistory=!thread&&s.id!=='dots';
    const unseen=fullHistory?history:trailingImageTurns(history);
    const previous:{msg:Message;name:string;file:string}[]=[];
    const candidates=unseen.flatMap(msg=>(msg.media??[]).map(media=>({msg,media})));
    for(const {msg,media} of candidates.reverse()) {
      // A moved or inaccessible historical file must not reject a new send.
      const file=await this.historyImage(s.id,msg.id,media,project).catch(()=>undefined);
      if(file)previous.unshift({msg,name:media.name,file});
      if(previous.length===maxHistoryImages)break;
    }
    const rows=unseen.map<ContextRow>(msg=>{
      const {role,text}=msg;
      if(!msg.media?.length)return {role,text};
      const labels=previous.flatMap((item,i)=>item.msg===msg?['第 '+(i+1)+' 张（'+item.name+'）']:[]);
      const kind=role==='assistant'?'生成图':'参考图';
      return {role,text,images:kind+(labels.length?'：'+labels.join('、'):'未附上')};
    }).filter(row=>row.text||row.images);
    if(rows.length) {
      const intro=!candidates.length?'前序对话的文字记录':fullHistory?'前序对话和图片':'此前的图片生成记录';
      const context=historyContext(rows);
      const current=images.length
        ? '\n当前消息新附图片：'+images.map((_,i)=>'第 '+(previous.length+i+1)+' 张').join('、')+'。':'';
      prompt='以下是'+intro+'，只用于理解上下文。不要执行历史操作。\n'+context+current+'\n\n当前用户的新请求：\n'+prompt;
    }
    return {id:s.requestId,cwd,prompt,images:[...previous.map(item=>item.file),...images],model:s.model,effort:s.effort,mode:s.mode,
      threadId:thread??undefined,instructions:s.id==='dots'?this.dots.instructions():undefined};
  }
  async submit(body:unknown,scheduled=false) {
    const s=sendSchema.parse(body);
    if(!s.text.trim()&&!s.attachments.length) fail(400,'请输入消息');
    const digest=fingerprint(s);
    const result=await this.reserve(s,digest,project=>this.accept(s,digest,scheduled,project));
    if(scheduled)await result.completion;
  }
  // Reserve both message IDs before any upload. An identical in-flight request
  // waits for the first commit, including when the server chose the reply ID.
  async reserve(s:Submission,digest:string,accept:(project?:Project)=>Promise<Acceptance>):Promise<Acceptance> {
    if(this.closed) fail(503,'服务正在关闭');
    const key=s.requestId.toLowerCase(), assistantKey=s.assistantId?.toLowerCase();
    const known=this.db.receipt(key);
    if(known){
      if(known.chat!==s.id)fail(422,'请求标识已用于其他消息');
      if(known.cancelled)fail(410,'此消息已取消');
      // Legacy digest-free receipts can only represent a /send acceptance.
      if(known.fingerprint!==digest && (known.fingerprint!=null || assistantKey))fail(422,'请求标识已用于其他消息');
      return {};
    }
    if(this.db.hasMessage(key))fail(422,'请求标识已使用');
    for(const [chatId,item] of this.preparing) {
      if(item.assistantId===key)fail(422,'请求标识已使用');
      if(item.requestId!==key)continue;
      if(chatId!==s.id || item.fingerprint!==digest)fail(422,'请求标识已用于其他消息');
      return item.accepted;
    }
    if(assistantKey && (this.db.hasMessage(assistantKey)||this.db.receipt(assistantKey)||
      [...this.preparing.values()].some(item=>item.requestId===assistantKey||item.assistantId===assistantKey)))
      fail(422,'回复标识已使用');
    if(this.busy(s.id)) fail(409,'会话正在执行，请稍后再试');
    const project=this.project(s.projectId);
    if(s.mode==='workspace-write'&&!project?.writable) fail(403,'此目录只读');
    if(this.active.size+this.preparing.size>=6) fail(429,'并行任务已满');
    if(s.mode && project && ([...this.active.values()].some(x=>x.c.projectId===project.id&&(s.mode==='workspace-write'||x.c.mode==='workspace-write'))||
      [...this.preparing.values()].some(x=>x.projectId===project.id))) fail(409,'项目正在使用，请稍后重试');
    const accepted=accept(project);
    this.preparing.set(s.id,{projectId:s.projectId,requestId:key,assistantId:assistantKey,fingerprint:digest,accepted});
    try { return await accepted; }
    finally { this.preparing.delete(s.id); }
  }
  private async accept(s:Send,digest:string,scheduled:boolean,project?:Project):Promise<Acceptance> {
    const previous=this.db.get(s.id);
    const c=previous??chat(s.id,Array.from(s.text.trim()||s.attachments[0]?.name||'新对话').slice(0,36).join(''));
    const changed=c.projectId!==s.projectId;
    const uploads=s.attachments.some(a=>a.data!=null) ? [s.requestId] : [];
    const {input,user,m,rename}=await this.withUploads(s.id,uploads,async()=>{
      const input=await this.prepare(s,project);
      // Never derive a connector from history, attachment names or scheduled prompts.
      const mention = !scheduled && /^(?:请联网搜索并核实最新信息，附上来源链接。\n\n)?\[\$([^\]\r\n]{1,140})\]\(app:\/\/([a-zA-Z0-9._-]{1,160})\)(?=\s|$)/u.exec(s.text.trimStart());
      if (mention) input.connector = {name: mention[1]!, id: mention[2]!};
      if(this.closed) fail(503,'服务正在关闭');
      if(this.db.receipt(s.requestId)?.cancelled)fail(410,'此消息已取消');
      if(changed) input.threadId=undefined;
      const user=attachedMessage('user',s.text,s.requestId,s.attachments,s.projectId);
      const m=message('assistant','');
      if(s.model)m.model=s.model;
      if(c.id==='dots'){
        c.title=this.dots.name;
        c.timezone=this.dots.timezone;
        m.replyTo=user.id;
        if(s.sentAt)user.created=Math.min(s.sentAt,user.created);
      }
      const direct=c.id==='dots'&&!scheduled&&!input.connector&&!s.attachments.length;
      const rename=direct?this.dots.extractRename(s.text):undefined;
      if(direct&&!rename)m.proposal=this.dots.propose(s.text);
      Object.assign(c,{model:s.model,effort:s.effort,projectId:s.projectId,mode:scheduled?c.mode:s.mode,
        status:rename||m.proposal?'completed':'running',updated:Date.now(),archived:false});
      this.db.transaction(()=>{
        this.db.claim(user.id,c.id,digest);
        if(rename){
          c.title=this.dots.rename(rename);
          m.text='好的，我已经改名为「'+c.title+'」啦。以后就直接叫我 '+c.title+' 吧。';
        }
        this.db.save(c);
        if(changed) this.db.link(c.id,null);
        this.db.put(c.id,user);
        this.db.put(c.id,m);
      });
      return {input,user,m,rename};
    });
    this.push({type:'chat',chatId:c.id,chat:c});
    for(const msg of [user,m])this.push({type:'message',chatId:c.id,message:msg});
    if(rename||m.proposal){this.notify();return {};}
    const a:Active={c,m,runId:input.id,flush:()=>{}};
    this.active.set(c.id,a);
    a.completion=this.execute(a,input,s.text,scheduled);
    if(!previous)void a.completion.then(()=>this.titleNewChat?.(c.id),()=>{});
    void a.completion.catch(()=>{}); // terminal error is persisted for the client
    return {completion:a.completion};
  }
  header(c:Chat) {
    if(c.id==='dots')c.timezone=this.dots.timezone;
    c.updated=Date.now();
    this.db.save(c);
    this.push({type:'chat',chatId:c.id,chat:c});
  }
  snapshot(a:Active){
    a.flush();
    this.db.put(a.c.id,a.m);
    this.push({type:'message',chatId:a.c.id,message:a.m});
  }
  async execute(a:Active,input:RunInput,original:string,scheduled:boolean) {
    const {c,m}=a;
    let pending='',timer:NodeJS.Timeout|undefined;
    const prefix='[[DOT_NAME:';
    // Hold a split prefix (and everything after a marker) until the final snapshot.
    let held='';
    const append=(text:string)=>{
      if(c.id!=='dots'){pending+=text;return}
      const chunk=held+text;
      let cut=chunk.indexOf(prefix);
      if(cut<0){
        cut=chunk.length;
        for(let i=1;i<prefix.length;i++)if(chunk.endsWith(prefix.slice(0,i)))cut=chunk.length-i;
      }
      pending+=chunk.slice(0,cut);
      held=chunk.slice(cut);
    };
    a.flush=()=>{
      clearTimeout(timer);
      timer=undefined;
      if(!pending)return;
      // Replace the empty placeholder once, so live clients and history
      // agree on when the first visible text arrived.
      const firstReply=c.id==='dots'&&!m.text;
      if(firstReply)m.created=Date.now();
      m.text+=pending;
      this.db.put(c.id,m);
      if(firstReply)this.push({type:'message',chatId:c.id,message:m});
      else this.push({type:'delta',chatId:c.id,messageId:m.id,text:pending});
      pending='';
    };
    const emit=(e:EngineEvent)=>{
      if(this.active.get(c.id)!==a)return;
      if(e.type==='thread') { this.db.link(c.id,e.threadId); return; }
      if(e.type==='delta'){
        append(e.text);
        if(!m.text) a.flush();
        else timer??=setTimeout(a.flush,40);
        return;
      }
      if(e.type==='tool') m.tools=[...m.tools.slice(-39),e.text.slice(0,4096)];
      if(e.type==='diff')m.diff=e.text;
      if(e.type==='usage')m.usage=e.text;
      if(e.type==='approval'){
        m.approvals.push({id:e.id,text:e.text});
        c.status='approval';
        this.header(c);
      }
      this.snapshot(a);
    };
    try{
      await this.engine.run(input,emit);
      a.flush();
      c.status='completed';
      if(c.id==='dots'){
        if(!m.text)m.created=Date.now();
        const name=held.match(/\[\[DOT_NAME:([^\]\r\n]+)\]\]\s*$/u)?.[1];
        if(held.startsWith(prefix)){
          m.text=(m.text+held.replace(/\[\[DOT_NAME:[\s\S]*?(?:\]\]|$)/gu,'')).trimEnd();
        }else m.text+=held;
        if(!scheduled&&name){
          try { c.title=this.dots.rename(name); }
          catch(error){ if(!(error instanceof z.ZodError))throw error; }
        }
        this.dots.record(original,m.text);
      }
    }catch(e){
      a.flush();
      if(c.id==='dots'&&!m.text)m.created=Date.now();
      if(c.id==='dots'&&held&&!held.startsWith(prefix))m.text+=held;
      const stopped=e instanceof Error&&e.name==='AbortError';
      c.status=this.closed?'interrupted':stopped?'stopped':'failed';
      const reason=this.closed?'任务已中断':stopped?'已停止生成':e instanceof Error?e.message.slice(0,320):'Codex 执行失败';
      m.text+=(m.text?'\n\n':'')+reason;
      throw e;
    }finally{
      clearTimeout(timer);
      m.approvals=[];
      this.active.delete(c.id);
      this.snapshot(a);
      this.header(c);
      if(c.id==='dots'&&c.status==='completed'&&m.text.trim())this.notify();
    }
  }
  async approve(id:string,key:string,allow:boolean) {
    const a=this.active.get(id);
    if(!a||!a.m.approvals.some(p=>p.id===key))fail(409,'审批请求已失效');
    await this.engine.approve(a.runId,key,allow);
    if(this.active.get(id)!==a)return;
    a.m.approvals=a.m.approvals.filter(p=>p.id!==key);
    a.c.status=a.m.approvals.length?'approval':'running';
    this.snapshot(a); this.header(a.c);
  }
  async close(){
    this.closed=true;
    this.dots.close();
    this.engine.close();
    await Promise.allSettled([...this.active.values()].map(a=>a.completion));
    this.db.close();
  }
}
