import {z} from 'zod';
import type {FastifyInstance} from 'fastify';
import {fail, type Turns} from './turns.js';
import type {Chat} from './database.js';

const settings=z.strictObject({
  enabled:z.boolean(), model:z.string().trim().min(1).max(180).regex(/^[^\s\p{Cc}]+$/u),
  instructions:z.string().trim().max(1000),
});
const body=z.discriminatedUnion('action',[
  settings.extend({action:z.literal('settings')}),
  z.strictObject({action:z.literal('organize'),id:z.uuid().optional()}),
]);
type Work={id:string; image?:string};
const shorten=(value:string,n:number)=>Array.from(value).slice(0,n).join('');
function excerpt(source:string){
  return source.replace(/^(?:请联网搜索并核实最新信息，附上来源链接。\s*)?/u,'')
    .replace(/(?:https?:\/\/|sk-|Bearer\s+|data:)\S+/gi,'…')
    .replace(/(?:password|token|secret|api[_-]?key|密码|密钥)\s*[:=：]\s*\S+/gi,'…')
    .replace(/\s+/gu,' ').trim();
}

export class Titles {
  private readonly db;
  private config={enabled:true,model:'codex-review',instructions:''};
  private queue=new Map<string,Work>();
  private active?:AbortController;
  private completed=0;
  private failed=0;

  constructor(private turns:Turns){
    this.db=turns.db.db;
    this.db.exec('CREATE TABLE IF NOT EXISTS image_titles(message_id TEXT PRIMARY KEY REFERENCES messages(id) ON DELETE CASCADE,title TEXT NOT NULL, fallback INTEGER NOT NULL DEFAULT 0)');
    this.db.exec('CREATE TABLE IF NOT EXISTS title_settings(id INTEGER PRIMARY KEY CHECK(id=1),value TEXT NOT NULL)');
    const saved=this.db.prepare('SELECT value FROM title_settings WHERE id=1').get();
    if(saved)this.config=settings.parse(JSON.parse(String(saved.value)));
  }
  stop(){
    this.active?.abort();
    this.queue.clear();
    this.completed=this.failed=0;
  }
  private status(){
    return {...this.config,pending:this.queue.size,completed:this.completed,failed:this.failed};
  }
  routes(app:FastifyInstance){
    app.get('/titles',async()=>this.status());
    app.post('/titles',{bodyLimit:16384},async request=>{
      const change=body.parse(request.body);
      if(change.action==='settings'){
        const {action,...next}=change;
        this.db.prepare('INSERT OR REPLACE INTO title_settings VALUES(1,?)').run(JSON.stringify(next));
        this.stop();
        this.config=next;
      }else this.organize(change.id);
      return this.status();
    });
  }

  // Legacy headers have no origin flag. Only replace a title when it is exactly
  // the server's old, unedited first-message prefix.
  private source(c:Chat,image?:string){
    if(image){
      const row=this.db.prepare(
        "SELECT substr(json_extract(u.content,'$.text'),1,800) AS text FROM messages m "+
        "JOIN messages u ON u.seq=m.seq-1 AND u.chat=m.chat AND json_extract(u.content,'$.role')='user' "+
        "JOIN library_items i ON i.message_id=m.id AND i.image=1 AND i.hidden=0 "+
        "WHERE m.chat=? AND m.id=? AND json_extract(m.content,'$.role')='assistant' "+
        "AND coalesce(json_extract(m.content,'$.replyTo'),u.id)=u.id"
      ).get(c.id,image);
      return String(row?.text??'').trim();
    }
    if(c.titleSource==='manual')return '';
    const first=this.db.prepare("SELECT json_extract(content,'$.text') AS text FROM messages WHERE chat=? AND json_extract(content,'$.role')='user' ORDER BY seq LIMIT 1").get(c.id);
    const text=String(first?.text??'').trim();
    if(!c.titleSource && c.title!==shorten(text,36))return '';
    return shorten(text,800);
  }

  private organize(id?:string){
    if(this.queue.size)fail(409,'正在整理标题，请稍后再试');
    const specific=id?this.turns.db.get(id):undefined;
    if(id&&!specific)fail(404,'对话不存在');
    this.completed=this.failed=0;
    for(const c of specific?[specific]:this.turns.db.list()){
      if(c.id==='dots'||c.archived||this.turns.busy(c.id)){
        if(id)fail(409,'请先取消归档并等待本轮对话结束');
        continue;
      }
      if((id||c.titleSource!=='auto')&&this.source(c))this.enqueue(c.id);
      else if(id)fail(409,'此对话已手动命名或没有可整理的文字，已保留原标题');
      if(this.queue.size>=50)break;
      const images=this.db.prepare(
        "SELECT m.id FROM messages m JOIN library_items i ON i.message_id=m.id "+
        "LEFT JOIN image_titles t ON t.message_id=m.id WHERE m.chat=? AND i.hidden=0 AND i.image=1 "+
        "AND json_extract(m.content,'$.role')='assistant' AND (? OR t.title IS NULL OR t.fallback=1) "+
        "ORDER BY m.seq DESC LIMIT ?"
      ).all(c.id,Number(Boolean(id)),50-this.queue.size);
      for(const image of images)this.enqueue(c.id,String(image.id));
      if(this.queue.size>=50)break;
    }
  }

  add(id:string,image?:string){
    if(id==='dots'||!this.config.enabled||!this.turns.engine.title||this.turns.closed)return;
    if(this.queue.size>=100)return;
    if(!this.queue.size)this.completed=this.failed=0;
    this.enqueue(id,image);
  }
  private enqueue(id:string,image?:string){
    this.queue.set(image?'image:'+image:id,{id,image});
    if(!this.active)setImmediate(()=>this.next());
  }
  private next(){
    if(this.active||!this.queue.size||this.turns.closed)return;
    const [key,work]=this.queue.entries().next().value!;
    const controller=this.active=new AbortController();
    const timeout=setTimeout(()=>controller.abort(),20_000);
    void this.generate(work,controller.signal).catch(()=>{this.failed++}).finally(()=>{
      clearTimeout(timeout);
      if(this.queue.get(key)===work)this.queue.delete(key);
      this.active=undefined;
      if(this.queue.size)setImmediate(()=>this.next());
    });
  }
  private async generate({id,image}:Work,signal:AbortSignal){
    const c=this.turns.db.get(id);
    if(!c||c.archived)return;
    const text=excerpt(this.source(c,image));
    if(!text)return;
    const config=this.config;
    let title='',fallback=false;
    try{
      if(!this.turns.engine.title)throw Error();
      const result=await this.turns.engine.title({
        kind:image?'image':'chat',model:config.model,instructions:config.instructions,text,
      },signal);
      title=result.trim().replace(/^(?:标题[:：]\s*)?["“「《]*|["”」》。]+$/gu,'').trim();
      if(!title||title.length>72||/[\p{Cc}\p{Cf}]/u.test(title)||excerpt(title)!==title)throw Error();
    }catch{
      fallback=true;
      title=shorten(text.replace(/^(?:请|帮我|生成|创建|设计|绘制|画|一张|一个|一间)+/u,'').trim()||text,20);
    }
    if(config!==this.config||this.turns.closed||!this.db.isOpen)return;
    const current=this.turns.db.get(id);
    if(!current||current.archived||excerpt(this.source(current,image))!==text)return;
    if(fallback)this.failed++;
    if(image){
      this.db.prepare('INSERT INTO image_titles VALUES(?,?,?) ON CONFLICT(message_id) DO UPDATE SET title=excluded.title,fallback=excluded.fallback WHERE image_titles.fallback=1 OR excluded.fallback=0')
        .run(image,title,Number(fallback));
    }else{
      if(this.turns.busy(id)||current.title!==c.title||(fallback&&current.titleSource==='auto'))return;
      current.title=title;
      current.titleSource=fallback?'fallback':'auto';
      this.turns.db.save(current);
      this.turns.push({type:'chat',chatId:id,chat:current});
    }
    if(!fallback)this.completed++;
  }
}
