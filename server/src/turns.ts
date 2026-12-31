import { randomUUID } from 'node:crypto';
import { mkdir, writeFile, stat, realpath, rm } from 'node:fs/promises';
import { join } from 'node:path';
import { z } from 'zod';
import { chat, message, Database, type Chat, type Message } from './database.js';
import { Dots } from './dots.js';
import { resolveFile, type Project } from './files.js';
import type { CodexEngine, RunInput, EngineEvent } from './types.js';

export const idSchema = z.union([z.uuid(), z.literal('dots')]);
const sendSchema = z.object({
  id:idSchema, requestId:z.uuid(), text:z.string().max(150000).default(''),
  projectId:z.string().max(128).default(''), model:z.string().max(180).default(''),
  effort:z.string().max(32).default(''), mode:z.enum(['read-only','workspace-write']).default('read-only'),
  attachments:z.array(z.object({
    name:z.string().min(1).max(180).regex(/^[^\\/:*\x00-\x1f]+$/).refine(n=>n!=='.'&&n!=='..'),
    path:z.string().min(1).optional(),data:z.string().optional()
  })).max(12).default([])
});
type Send = z.infer<typeof sendSchema>;
export function fail(statusCode:number, reason:string):never {
  throw Object.assign(Error(reason),{statusCode});
}
type Active = { c:Chat; m:Message; runId:string; completion?:Promise<void>; flush:()=>void };
export class Turns {
  active = new Map<string,Active>();
  preparing = new Map<string,{projectId:string;requestId:string}>();
  dots:Dots;
  closed=false;
  constructor(readonly dir:string,readonly db:Database,readonly engine:CodexEngine,
      readonly projects:Project[],readonly push:(event:object)=>void) {
    this.dots = new Dots(dir, async prompt=>{
      const c = this.db.get('dots')!;
      await this.submit({...c,requestId:randomUUID(),text:prompt,mode:'read-only'},true);
    });
  }
  project(id:string) {
    if(!id) return;
    return this.projects.find(p=>p.id===id) ?? fail(403,'项目未授权');
  }
  busy(id:string) { return this.active.has(id)||this.preparing.has(id); }
  async prepare(s:Send,project?:Project):Promise<RunInput> {
    const cwd=project?.root??join(this.dir,'work',s.id);
    if(!project) await mkdir(cwd,{recursive:true,mode:0o700});
    if(project && await realpath(cwd)!==cwd) fail(403,'项目目录已更改');
    let total=0;
    const images:string[]=[], refs:string[]=[];
    for(const [index,a] of s.attachments.entries()){
      if((a.path==null)===(a.data==null)) fail(400,'附件内容无效');
      let file:string;
      if(a.path){
        if(!project) fail(400,'请先选择项目');
        file=await resolveFile(project,a.path);
        total+=(await stat(file)).size;
      }else{
        const bytes=Buffer.from(a.data!,'base64');
        if(bytes.toString('base64')!==a.data) fail(400,'附件编码错误');
        total+=bytes.length;
        const folder=join(this.dir,'uploads',s.id,s.requestId,String(index));
        await mkdir(folder,{recursive:true,mode:0o700});
        file=join(folder,a.name);
        if(total<=12*1024*1024) await writeFile(file,bytes,{mode:0o600,flag:'wx'});
      }
      if(total>12*1024*1024) fail(413,'附件合计超过 12 MiB');
      if(/\.(png|jpe?g|webp|gif)$/i.test(file)) images.push(file);
      else refs.push(file);
    }
    let prompt=(s.text.trim()||'请查看附件')+(refs.length?'\n\n附件路径：'+JSON.stringify(refs):'');
    // A text-only branch never reuses a live thread or repeats an old tool call.
    if(s.id!=='dots'&&!this.db.thread(s.id)&&this.db.get(s.id)?.projectId===s.projectId){
      const history=this.db.through(s.id).map(({role,text})=>({role,text})).filter(row=>row.text);
      if(history.length) {
        const context=JSON.stringify(history).slice(-48000);
        prompt='以下是前序对话的文字记录，只用于理解上下文。不要执行历史操作。\n'+context+'\n\n当前用户的新请求：\n'+prompt;
      }
    }
    return {id:s.requestId,cwd,prompt,images,model:s.model,effort:s.effort,mode:s.mode,
      threadId:this.db.thread(s.id)??undefined,instructions:s.id==='dots'?this.dots.instructions():undefined};
  }
  async submit(body:unknown,scheduled=false) {
    const s=sendSchema.parse(body);
    if(this.closed) fail(503,'服务正在关闭');
    if(!s.text.trim()&&!s.attachments.length) fail(400,'请输入消息');
    const owner=this.db.owner(s.requestId);
    if(owner===s.id) return;
    if(owner||this.busy(s.id)) fail(409,'会话正在执行，请稍后再试');
    const project=this.project(s.projectId);
    if(s.mode==='workspace-write'&&!project?.writable) fail(403,'此目录只读');
    if(this.active.size+this.preparing.size>=6) fail(429,'并行任务已满');
    if(project && ([...this.active.values()].some(x=>x.c.projectId===project.id&&(s.mode==='workspace-write'||x.c.mode==='workspace-write'))||
      [...this.preparing.values()].some(x=>x.projectId===project.id))) fail(409,'项目正在使用，请稍后重试');
    const c=this.db.get(s.id)??chat(s.id,Array.from(s.text.trim()||s.attachments[0]?.name||'新对话').slice(0,36).join(''));
    const changed=c.projectId!==s.projectId;
    this.preparing.set(s.id,{projectId:s.projectId,requestId:s.requestId});
    try{
      const input=await this.prepare(s,project);
      if(this.closed) fail(503,'服务正在关闭');
      if(changed) input.threadId=undefined;
      const user=message('user',s.text,s.requestId);
      user.files=s.attachments.map(a=>a.name);
      const m=message('assistant','');
      if(s.model)m.model=s.model;
      if(c.id==='dots'&&!scheduled&&!s.attachments.length) m.proposal=this.dots.propose(s.text);
      Object.assign(c,{model:s.model,effort:s.effort,projectId:s.projectId,mode:scheduled?c.mode:s.mode,
        status:m.proposal?'completed':'running',updated:Date.now(),archived:false});
      this.db.transaction(()=>{
        this.db.claim(user.id,c.id);
        this.db.save(c);
        if(changed) this.db.link(c.id,null);
        this.db.put(c.id,user);
        this.db.put(c.id,m);
      });
      this.push({type:'chat',chatId:c.id,chat:c});
      for(const msg of [user,m])this.push({type:'message',chatId:c.id,message:msg});
      if(m.proposal)return;
      const a:Active={c,m,runId:input.id,flush:()=>{}};
      this.active.set(c.id,a);
      a.completion=this.execute(a,input,s.text);
      if(scheduled) return a.completion;
      void a.completion.catch(()=>{}); // terminal error is persisted for the client
    }catch(error){
      if(!this.closed && !this.db.owner(s.requestId) && s.attachments.some(a=>a.data!=null)){
        await rm(join(this.dir,'uploads',s.id,s.requestId),{recursive:true,force:true});
      }
      throw error;
    }finally{ this.preparing.delete(s.id); }
  }
  header(c:Chat) {
    c.updated=Date.now();
    this.db.save(c);
    this.push({type:'chat',chatId:c.id,chat:c});
  }
  snapshot(a:Active){
    a.flush();
    this.db.put(a.c.id,a.m);
    this.push({type:'message',chatId:a.c.id,message:a.m});
  }
  async execute(a:Active,input:RunInput,original:string) {
    const {c,m}=a;
    let pending='',timer:NodeJS.Timeout|undefined;
    a.flush=()=>{
      clearTimeout(timer);
      timer=undefined;
      if(!pending)return;
      m.text+=pending;
      this.db.put(c.id,m);
      this.push({type:'delta',chatId:c.id,messageId:m.id,text:pending});
      pending='';
    };
    const emit=(e:EngineEvent)=>{
      if(this.active.get(c.id)!==a)return;
      if(e.type==='thread') { this.db.link(c.id,e.threadId); return; }
      if(e.type==='delta'){
        pending+=e.text;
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
      if(c.id==='dots')this.dots.record(original,m.text);
    }catch(e){
      a.flush();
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
