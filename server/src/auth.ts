import { createHash, randomBytes, randomInt, randomUUID } from 'node:crypto';
import { chmodSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { DatabaseSync, type StatementSync } from 'node:sqlite';
import type { FastifyInstance } from 'fastify';

const lifetime = 10 * 60 * 1000;
const tries = 12;
const digest = (value: string) => createHash('sha256').update(value).digest('hex');

function deviceHash(header: string | undefined) {
  const match = /^Bearer +([a-zA-Z0-9_-]{43})$/i.exec(header ?? '');
  return match ? digest(match[1]) : undefined;
}

/** The CLI and server use separate connections to the same local database. */
export class Auth {
  private readonly db: DatabaseSync;
  private readonly lookup: StatementSync;

  constructor(dataDir: string) {
    mkdirSync(dataDir, { recursive: true, mode: 0o700 });
    const file = join(dataDir, 'auth.sqlite');
    this.db = new DatabaseSync(file, { timeout: 2000 });
    chmodSync(file, 0o600);
    this.db.exec(`
      PRAGMA journal_mode = WAL;
      PRAGMA foreign_keys = ON;
      CREATE TABLE IF NOT EXISTS pairing (
        id INTEGER PRIMARY KEY CHECK (id = 1),
        hash TEXT NOT NULL, expires INTEGER NOT NULL, attempts INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS devices (
        id TEXT PRIMARY KEY, hash TEXT NOT NULL UNIQUE, created INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS push_devices (
        device TEXT PRIMARY KEY REFERENCES devices(id) ON DELETE CASCADE,
        token TEXT NOT NULL UNIQUE, topic TEXT NOT NULL, environment TEXT NOT NULL
      );
    `);
    this.lookup = this.db.prepare('SELECT 1 FROM devices WHERE hash = ?');
  }

  issue(): string {
    const code = randomInt(1_000_000_000_000).toString().padStart(12, '0');
    this.db.prepare('INSERT OR REPLACE INTO pairing VALUES (1, ?, ?, ?)')
      .run(digest(code), Date.now() + lifetime, tries);
    return code;
  }

  private exchange(value: unknown): string | undefined {
    if (typeof value !== 'string') return;
    const code = value.replace(/[ -]/g, '');
    if (!/^\d{12}$/.test(code)) return;
    const hash = digest(code);
    this.db.exec('BEGIN IMMEDIATE');
    try {
      const now = Date.now();
      // A code can mint just one device, even across concurrent processes.
      const result = this.db.prepare(
        'DELETE FROM pairing WHERE hash = ? AND expires > ? AND attempts > 0'
      ).run(hash, now);
      let token: string | undefined;
      if (result.changes === 1) {
        token = randomBytes(32).toString('base64url');
        this.db.prepare('INSERT INTO devices VALUES (?, ?, ?)').run(randomUUID(), digest(token), now);
      } else {
        this.db.prepare(
          'UPDATE pairing SET attempts = attempts - 1 WHERE expires > ? AND attempts > 0'
        ).run(now);
      }
      this.db.exec('COMMIT');
      return token;
    } catch (error) {
      this.db.exec('ROLLBACK');
      throw error;
    }
  }

  valid(header: string | undefined): boolean {
    const hash = deviceHash(header);
    return !!(hash && this.db.isOpen && this.lookup.get(hash));
  }

  list(): { id: string; created: number }[] {
    return this.db.prepare('SELECT id, created FROM devices ORDER BY created DESC').all()
      .map(row => ({ id: String(row.id), created: Number(row.created) }));
  }

  pushToken(header:string|undefined, registration?:{token:string;topic:string;environment:string}) {
    const hash=deviceHash(header);
    if(!hash)return false;
    if(!registration){
      this.db.prepare('DELETE FROM push_devices WHERE device=(SELECT id FROM devices WHERE hash=?)').run(hash);
      return true;
    }
    return this.db.prepare('INSERT OR REPLACE INTO push_devices(device,token,topic,environment) SELECT id,?,?,? FROM devices WHERE hash=?')
      .run(registration.token,registration.topic,registration.environment,hash).changes===1;
  }

  subscribers(topic:string,environment:string) {
    return this.db.prepare('SELECT device,token FROM push_devices JOIN devices ON devices.id=push_devices.device WHERE topic=? AND environment=?')
      .all(topic,environment).map(row=>({device:String(row.device),token:String(row.token)}));
  }

  expirePush(device:string,token:string) {
    if(this.db.isOpen)this.db.prepare('DELETE FROM push_devices WHERE device=? AND token=?').run(device,token);
  }

  revoke(id: string): boolean {
    return this.db.prepare('DELETE FROM devices WHERE id = ?').run(id).changes === 1;
  }

  revokeAll(): void {
    this.db.exec('BEGIN IMMEDIATE; DELETE FROM devices; DELETE FROM pairing; COMMIT;');
  }

  register(app: FastifyInstance): void {
    app.addHook('onRequest', async (request, reply) => {
      reply.header('cache-control', 'no-store');
      const path = request.routeOptions.url;
      if (request.method === 'GET' && path === '/health') return;
      if (request.method === 'POST' && path === '/pair') return;
      if (!this.valid(request.headers.authorization)) {
        return reply.header('www-authenticate', 'Bearer').code(401)
          .send({ error: '请重新配对设备' });
      }
    });
    app.post<{ Body: { code?: unknown } }>('/pair', { bodyLimit: 1024 }, async (request, reply) => {
      const token = this.exchange(request.body?.code);
      if (!token) return reply.code(401).send({ error: '配对码无效或已过期，请在服务器重新生成' });
      return { token };
    });
    app.post('/logout', async request => {
      const hash = deviceHash(request.headers.authorization);
      if (hash) this.db.prepare('DELETE FROM devices WHERE hash = ?').run(hash);
      return { ok: true };
    });
    app.addHook('onClose', async () => this.close());
  }

  close(): void {
    if (this.db.isOpen) this.db.close();
  }
}
