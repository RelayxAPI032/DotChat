import { createHash, randomUUID } from 'node:crypto';
import type { Database } from './database.js';
import { compact, displayURL, type BrowserPlan } from './browserRules.js';

export interface BrowserVisit {
  id: string;
  messageId: string;
  created: number;
  title: string;
  url: string;
  excerpt: string;
  preview: boolean;
  source: 'browser' | 'search';
  status: string;
  links?:{title:string;url:string}[];
}
export type VisitContent = Pick<BrowserVisit,'title'|'url'|'excerpt'|'status'|'source'|'links'>;
const day = 86_400_000;
const digest = (value:string)=>createHash('sha256').update(value).digest('hex');

export class BrowserHistory {
  constructor(private readonly database: Database) {
    database.db.exec(`
      CREATE TABLE IF NOT EXISTS dot_visits(
        seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE NOT NULL,
        message TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
        created INTEGER NOT NULL, content TEXT NOT NULL, jpeg BLOB
      );
      CREATE INDEX IF NOT EXISTS dot_visits_message ON dot_visits(message,seq);
      CREATE TABLE IF NOT EXISTS dot_clicks(key TEXT PRIMARY KEY, created INTEGER NOT NULL);
      CREATE TABLE IF NOT EXISTS dot_observations(key TEXT PRIMARY KEY, value TEXT NOT NULL, created INTEGER NOT NULL);
    `);
    this.prune();
  }
  private prune() {
    const db = this.database.db;
    db.prepare('DELETE FROM dot_visits WHERE created < ? OR seq <= (SELECT seq FROM dot_visits ORDER BY seq DESC LIMIT 1 OFFSET 120)').run(Date.now()-30*day);
    db.prepare('DELETE FROM dot_clicks WHERE created < ?').run(Date.now()-3*day);
    db.prepare(`DELETE FROM dot_observations WHERE created < ? OR rowid IN
      (SELECT rowid FROM dot_observations ORDER BY created DESC LIMIT -1 OFFSET 256)`).run(Date.now()-90*day);
  }
  record(messageId:string, value:VisitContent, jpeg?:Buffer) {
    const url = displayURL(value.url);
    const msg = this.database.getMessage('dots',messageId);
    if (!url || msg?.role !== 'assistant') return;
    const visit: BrowserVisit = {id:randomUUID(),messageId,created:Date.now(),url,
      title:compact(value.title,100) || new URL(url).hostname, excerpt:compact(value.excerpt,260),
      preview:!!jpeg, status:compact(value.status,48),source:value.source,links:value.links};
    this.database.db.prepare('INSERT INTO dot_visits(id,message,created,content,jpeg) VALUES(?,?,?,?,?)')
      .run(visit.id,messageId,visit.created,JSON.stringify(visit),jpeg ?? null);
    this.prune();
    return visit;
  }
  list(messageId?:string, before?:string) {
    this.prune();
    const rows = this.database.db.prepare(`SELECT content FROM dot_visits WHERE
      (? IS NULL OR message=?) AND (? IS NULL OR seq<(SELECT seq FROM dot_visits WHERE id=?))
      ORDER BY seq DESC LIMIT 31`).all(messageId??null,messageId??null,before??null,before??null);
    const items = rows.slice(0,30).map(row=>JSON.parse(String(row.content)) as BrowserVisit);
    return {items,next:rows.length>30?items.at(-1)?.id:undefined};
  }
  references() {
    const result=new Map<string,{visitId:string;count:number}>();
    const rows=this.database.db.prepare('SELECT id,message FROM dot_visits WHERE created>=? ORDER BY seq DESC LIMIT 120')
      .all(Date.now()-30*day);
    for (const row of rows) {
      const key=String(row.message);
      const value=result.get(key);
      if(value)value.count++;
      else result.set(key,{visitId:String(row.id),count:1});
    }
    return result;
  }
  preview(id:string) {
    const row = this.database.db.prepare('SELECT jpeg FROM dot_visits WHERE id=? AND created>=?')
      .get(id,Date.now()-30*day);
    return row?.jpeg ? Buffer.from(row.jpeg as Uint8Array) : undefined;
  }
  clear() {
    this.database.db.exec('DELETE FROM dot_visits; DELETE FROM dot_observations');
  }

  // Persist BEFORE a click. Timeouts, a stop, or a process crash after submission
  // are ambiguous and must not turn into a second click on a retry.
  reserve(plan:BrowserPlan, timezone:string) {
    const today = new Intl.DateTimeFormat('sv-SE',{timeZone:timezone}).format(new Date());
    const key = digest(JSON.stringify([new URL(plan.url).hostname,plan.action,today]));
    return this.database.db.prepare('INSERT OR IGNORE INTO dot_clicks(key,created) VALUES(?,?)')
      .run(key,Date.now()).changes === 1;
  }
  observe(plan:BrowserPlan, text:string, taskId?:string) {
    const key = digest(JSON.stringify([taskId,plan.url,plan.accountId,plan.label,plan.via]));
    const value = digest(text.replace(/\s+/g,' ').trim());
    const db = this.database.db;
    const previous = db.prepare('SELECT value FROM dot_observations WHERE key=?').get(key);
    db.prepare('INSERT OR REPLACE INTO dot_observations(key,value,created) VALUES(?,?,?)').run(key,value,Date.now());
    return !previous ? 'first' : previous.value === value ? 'same' : 'changed';
  }
}
