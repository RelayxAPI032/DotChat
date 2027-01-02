import { DatabaseSync } from 'node:sqlite';
import { randomUUID } from 'node:crypto';
import { join } from 'node:path';
import type { Mode } from './types.js';

export interface Chat {
  titleSource?:'manual'|'auto'|'fallback';
  id:string; title:string; projectId:string; pinned:boolean; archived:boolean; updated:number;
  status:string; mode:Mode; model:string; effort:string; timezone?:string; historyRevision?:number;
}
export interface MessageMedia {
  index:number; name:string; kind:'image'; projectId?:string; path?:string;
}
export interface Message {
  media?:MessageMedia[]; replyTo?:string;
  projectFiles?:{index:number;projectId:string;path:string}[];
  id:string; role:string; text:string; created:number; tools:string[]; diff:string; usage:string;
  proposal?:string; model?:string; approvals:{id:string;text:string}[]; files:string[];
  browser?:{visitId:string;count:number};
}
export function chat(id:string, title:string):Chat {
  return {id,title,projectId:'',pinned:false,archived:false,updated:Date.now(),status:'idle',mode:'read-only',model:'',effort:''};
}
export function message(role:string, text:string, id:string=randomUUID()):Message {
  return {id,role,text,created:Date.now(),tools:[],diff:'',usage:'',approvals:[],files:[]};
}
export class Database {
  db: DatabaseSync;
  constructor(dataDir:string) {
    this.db=new DatabaseSync(join(dataDir,'chat.sqlite'));
    this.db.exec(`
      PRAGMA journal_mode=WAL;
      PRAGMA synchronous=NORMAL;
      PRAGMA foreign_keys=ON;
      CREATE TABLE IF NOT EXISTS chats(id TEXT PRIMARY KEY, header TEXT NOT NULL, thread TEXT UNIQUE);
      CREATE TABLE IF NOT EXISTS messages(seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE, chat TEXT NOT NULL REFERENCES chats(id) ON DELETE CASCADE, content TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS by_chat ON messages(chat,seq);
      CREATE TABLE IF NOT EXISTS dot_context(id INTEGER PRIMARY KEY CHECK (id=1), start_after INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS requests(id TEXT PRIMARY KEY,chat TEXT NOT NULL);
      CREATE INDEX IF NOT EXISTS request_uuid ON requests(id COLLATE NOCASE);
      CREATE INDEX IF NOT EXISTS message_uuid ON messages(id COLLATE NOCASE);
      CREATE TABLE IF NOT EXISTS request_receipts(
        id TEXT PRIMARY KEY REFERENCES requests(id), fingerprint TEXT
      );
    `);
    if (!this.get('dots')) this.save(chat('dots','Dot'));
    for(const c of this.list()) {
      if(!['running','approval'].includes(c.status)) continue;
      this.transaction(()=>{
        c.status='interrupted';
        this.save(c);
        const last=this.page(c.id).messages.at(-1);
        if(last?.role==='assistant') {
          last.approvals=[];
          if(c.id==='dots'&&!last.text)last.created=Date.now();
          last.text+='\n\n服务重启，任务已中断。请先核对已完成的操作。';
          this.put(c.id,last);
        }
      });
    }
  }
  transaction<T>(fn:()=>T):T {
    this.db.exec('BEGIN IMMEDIATE');
    try { const result=fn(); this.db.exec('COMMIT'); return result; }
    catch(e) { this.db.exec('ROLLBACK'); throw e; }
  }
  list(q=''):Chat[] {
    const stmt = q ? this.db.prepare(`SELECT header FROM chats WHERE instr(lower(json_extract(header,'$.title')),lower(?)) OR id IN (SELECT chat FROM messages WHERE instr(lower(json_extract(content,'$.text')),lower(?)))`) : this.db.prepare('SELECT header FROM chats');
    return stmt.all(...(q?[q,q]:[])).map(row=>JSON.parse(String(row.header)) as Chat)
      .sort((a,b)=>Number(b.pinned)-Number(a.pinned)||b.updated-a.updated);
  }
  get(id:string):Chat|undefined {
    const row=this.db.prepare('SELECT header FROM chats WHERE id=?').get(id);
    return row && JSON.parse(String(row.header));
  }
  save(c:Chat) {
    this.db.prepare('INSERT INTO chats(id,header) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET header=excluded.header').run(c.id,JSON.stringify(c));
  }
  remove(id:string) { this.db.prepare('DELETE FROM chats WHERE id=?').run(id); }
  removeDotMessage(m:Message) {
    return this.transaction(()=>{
      // Legacy turns were inserted as consecutive pairs. Keep an orphaned
      // reply from being associated with the preceding turn after deletion.
      if(m.role==='user'){
        const next=this.db.prepare('SELECT content FROM messages WHERE chat=? AND seq=(SELECT seq+1 FROM messages WHERE id=?)')
          .get('dots',m.id);
        if(next){
          const reply=JSON.parse(String(next.content)) as Message;
          if(reply.role==='assistant'&&!reply.replyTo)this.put('dots',{...reply,replyTo:m.id});
        }
      }
      this.db.prepare('DELETE FROM messages WHERE chat=? AND id=?').run('dots',m.id);
      const c=this.get('dots')!;
      c.historyRevision=(c.historyRevision??0)+1;
      this.save(c);
      return c.historyRevision;
    });
  }
  thread(id:string) { return this.db.prepare('SELECT thread FROM chats WHERE id=?').get(id)?.thread as string|undefined|null; }
  findThread(thread:string) { return this.db.prepare('SELECT id FROM chats WHERE thread=?').get(thread)?.id as string|undefined; }
  link(id:string,thread:string|null) { this.db.prepare('UPDATE chats SET thread=? WHERE id=?').run(thread,id); }
  resetDotContext() {
    this.transaction(()=>{
      this.link('dots',null);
      this.db.prepare("INSERT OR REPLACE INTO dot_context(id,start_after) SELECT 1,coalesce(max(seq),0) FROM messages WHERE chat='dots'").run();
    });
  }
  dotContext():Message[] {
    const rows=this.db.prepare("SELECT content FROM messages WHERE chat='dots' AND seq>coalesce((SELECT start_after FROM dot_context WHERE id=1),0) ORDER BY seq DESC LIMIT 50").all();
    return rows.reverse().map(row=>JSON.parse(String(row.content)) as Message);
  }
  // Keep the original two-column requests table for rollback. A missing receipt
  // is a legacy acceptance. An explicit NULL fingerprint is a pre-send stop.
  receipt(request:string) {
    const row=this.db.prepare(`SELECT r.chat, d.id AS detail, d.fingerprint
      FROM requests r LEFT JOIN request_receipts d ON r.id=d.id
      WHERE r.id=? COLLATE NOCASE`).get(request);
    return row && {chat:String(row.chat), fingerprint:row.fingerprint, cancelled:row.detail!=null && row.fingerprint==null};
  }
  hasMessage(request:string) {
    return !!this.db.prepare('SELECT 1 FROM messages WHERE id=? COLLATE NOCASE').get(request);
  }
  // Called inside the same transaction that creates the messages, before Codex runs.
  claim(request:string,id:string,fingerprint:string|null) {
    this.db.prepare('INSERT INTO requests(id,chat) VALUES(?,?)').run(request,id);
    this.db.prepare('INSERT INTO request_receipts(id,fingerprint) VALUES(?,?)').run(request,fingerprint);
  }
  put(id:string,m:Message) {
    this.db.prepare('INSERT INTO messages(id,chat,content) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET content=excluded.content WHERE chat=excluded.chat').run(m.id,id,JSON.stringify(m));
  }
  getMessage(chatId:string,id:string):Message|undefined {
    const row=this.db.prepare('SELECT content FROM messages WHERE chat=? AND id=?').get(chatId,id);
    return row && JSON.parse(String(row.content));
  }
  through(id:string, last?:string): Message[] {
    const rows=this.db.prepare('SELECT content FROM messages WHERE chat=? AND seq <= CASE WHEN ? IS NULL THEN 9223372036854775807 ELSE (SELECT seq FROM messages WHERE chat=? AND id=?) END ORDER BY seq DESC LIMIT 50')
      .all(id,last??null,id,last??null);
    return rows.reverse().map(row=>JSON.parse(String(row.content)) as Message);
  }
  page(id:string,before?:string,limit=50) {
    const rows=this.db.prepare('SELECT content FROM messages WHERE chat=? AND seq < COALESCE((SELECT seq FROM messages WHERE chat=? AND id=?),9223372036854775807) ORDER BY seq DESC LIMIT ?').all(id,id,before??'',limit+1);
    return {messages:rows.slice(0,limit).reverse().map(row=>JSON.parse(String(row.content)) as Message),more:rows.length>limit};
  }
  close(){ this.db.close(); }
}
