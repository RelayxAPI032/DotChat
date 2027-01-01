import { createHash, randomUUID } from 'node:crypto';
import sharp from 'sharp';
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import type { Database, Message } from './database.js';
import { readProjectFile, type Project } from './files.js';
import { attachmentSchema, fail } from './turns.js';

const pageSize = 30;
const maxBytes = 12 * 1024 * 1024;
const identifier = z.string().regex(/^[a-zA-Z0-9_-]{1,80}$/);
const query = z.strictObject({
  filter: z.enum(['recommended', 'favorites', 'images', 'all']).default('recommended'),
  q: z.string().trim().max(150).default(''),
  cursor: z.string().regex(/^(?:[0-9]{1,16}:[a-zA-Z0-9_-]{1,80})?$/).default(''),
});
const mutation = z.discriminatedUnion('action', [
  z.strictObject({
    action: z.literal('upload'),
    name: attachmentSchema.shape.name.refine(name => name === name.trim() && !/\p{Cc}/u.test(name)),
    data: z.string(),
  }),
  z.strictObject({action: z.literal('favorite'), id: identifier, favorite: z.boolean()}),
  z.strictObject({action: z.literal('remove'), id: identifier}),
]);

// Attachments are immutable once accepted. Index only their metadata at insert
// time, never the growing transcript or a second copy of the original bytes.
// A plain SQL trigger also covers old server builds during a rollback.
function indexAttachments(db: Database) {
  const index = `
    INSERT INTO library_items(id, name, created, image, message_id, position)
    SELECT 'm_' || m.id || '_' || f.key, f.value, json_extract(m.content, '$.created'),
      EXISTS(SELECT 1 FROM json_each(m.content, '$.media') AS img
        WHERE json_extract(img.value, '$.index') = f.key AND json_extract(img.value, '$.kind') = 'image')
      OR lower(f.value) GLOB '*.png' OR lower(f.value) GLOB '*.jpg' OR lower(f.value) GLOB '*.jpeg'
      OR lower(f.value) GLOB '*.gif' OR lower(f.value) GLOB '*.webp' OR lower(f.value) GLOB '*.heic'
      OR lower(f.value) GLOB '*.heif',
      m.id, f.key
    FROM messages AS m, json_each(m.content, '$.files') AS f`;
  db.transaction(() => {
    const installed = db.db.prepare("SELECT 1 FROM sqlite_schema WHERE type='trigger' AND name='library_insert'").get();
    db.db.exec(`
      CREATE TABLE IF NOT EXISTS library_items(
        id TEXT PRIMARY KEY, name TEXT NOT NULL, created INTEGER NOT NULL, image INTEGER NOT NULL,
        message_id TEXT REFERENCES messages(id) ON DELETE CASCADE, position INTEGER,
        starred INTEGER, hidden INTEGER NOT NULL DEFAULT 0
      );
      CREATE INDEX IF NOT EXISTS library_source ON library_items(message_id);
      CREATE INDEX IF NOT EXISTS library_recent ON library_items(created DESC, id DESC);
      CREATE INDEX IF NOT EXISTS library_recommended ON library_items(coalesce(starred, created) DESC, id DESC);
      CREATE TABLE IF NOT EXISTS library_content(
        id TEXT PRIMARY KEY REFERENCES library_items(id) ON DELETE CASCADE, bytes BLOB NOT NULL
      );
    `);
    if (!installed) {
      db.db.exec(`
        ${index};
        CREATE TRIGGER library_insert AFTER INSERT ON messages
          WHEN json_array_length(NEW.content, '$.files') > 0
          BEGIN ${index} WHERE m.seq = NEW.seq; END;
      `);
    }
  });
}

export function libraryRoutes(app: FastifyInstance, db: Database, dir: string, projects: Project[]) {
  indexAttachments(db);
  const uploads: Project = {root: dir, id: '', name: '', writable: false};

  app.get('/library', async request => {
    const {filter, q, cursor} = query.parse(request.query);
    const [stamp, lastID] = cursor.split(':');
    const before = cursor ? Number(stamp) : Number.MAX_SAFE_INTEGER;
    if (!Number.isSafeInteger(before)) fail(400, '分页位置无效');
    // Recommend recent additions and recently starred items. Keep the full
    // catalog ordered by original creation time, even after a favorite changes.
    const rank = filter === 'recommended' ? 'coalesce(i.starred, i.created)' : 'i.created';
    const rows = db.db.prepare(`
      WITH entries AS (
      SELECT i.id, i.name, i.created, i.image, i.starred, m.chat, ${rank} AS rank,
        json_extract(c.header,'$.title') AS conversation,
        CASE WHEN json_extract(m.content,'$.role')='assistant'
          THEN coalesce((SELECT title FROM image_titles WHERE message_id=m.id), (
            SELECT nullif(substr(trim(json_extract(u.content,'$.text')),1,80),'') FROM messages u
            WHERE u.seq=m.seq-1 AND u.chat=m.chat AND json_extract(u.content,'$.role')='user'
              AND u.id=coalesce(json_extract(m.content,'$.replyTo'), u.id)
          ), nullif(json_extract(c.header,'$.title'),''), i.name) ELSE i.name END AS title
      FROM library_items i
      LEFT JOIN messages m ON m.id = i.message_id
      LEFT JOIN chats c ON c.id = m.chat
      WHERE i.hidden=0 AND (${rank}, i.id) < (?,?)
        AND (? <> 'favorites' OR i.starred IS NOT NULL)
        AND (? <> 'images' OR i.image=1)
      )
      SELECT * FROM entries
      WHERE ?='' OR instr(lower(name),lower(?)) OR instr(lower(conversation),lower(?))
        OR instr(lower(title),lower(?))
      ORDER BY rank DESC, id DESC LIMIT ?
    `).all(before, lastID ?? '', filter, filter, q, q, q, q, pageSize + 1);
    const last = rows[pageSize - 1];
    return {
      items: rows.slice(0, pageSize).map(row => ({
        id: row.id, name: row.name, title: row.title, created: row.created,
        image: Boolean(row.image), favorite: row.starred !== null, chatId: row.chat ?? undefined,
      })),
      next: rows.length > pageSize ? String(last.rank) + ':' + String(last.id) : undefined,
    };
  });

  async function readItem(id: string, imageOnly: boolean) {
    const row = db.db.prepare(`
      SELECT i.name, i.image, i.message_id, i.position, m.content, m.chat, b.bytes
      FROM library_items i LEFT JOIN library_content b ON b.id=i.id
        LEFT JOIN messages m ON m.id=i.message_id WHERE i.id=? AND i.hidden=0
    `).get(id) ?? fail(404, '资料不存在');
    if (imageOnly && !row.image) fail(415, '此资料不是图片');
    if (row.bytes instanceof Uint8Array) return Buffer.from(row.bytes);
    if (!row.content) fail(404, '附件不存在');
    const message: Message = JSON.parse(String(row.content));
    const ref = message.media?.find(m => m.index === row.position && m.path)
      ?? message.projectFiles?.find(m => m.index === row.position);
    const project = ref ? projects.find(p => p.id === ref.projectId) : uploads;
    if (!project || (ref && !ref.path)) fail(403, '此项目已无法访问');
    const path = ref?.path ?? ['uploads', row.chat, row.message_id, row.position, row.name].join('/');
    try {
      return await readProjectFile(project, path);
    } catch (error) {
      if ((error as {statusCode?: number}).statusCode) throw error;
      fail(404, '原文件已移走或无法访问');
    }
  }

  app.get('/library/file', async (request, reply) => {
    const {id} = z.strictObject({id: identifier}).parse(request.query);
    const bytes = await readItem(id, false);
    return reply.type('application/octet-stream').header('X-Content-Type-Options', 'nosniff').send(bytes);
  });

  // Always check visibility and re-open project references before a cache hit.
  // Bound simultaneous decodes and keep only small, content-keyed thumbnails.
  const thumbs = new Map<string, Buffer>();
  let active = 0;
  app.get('/library/image', async (request, reply) => {
    const {id, size} = z.strictObject({id: identifier, size: z.enum(['thumb', 'preview'])}).parse(request.query);
    const small = size === 'thumb';
    if (active >= (small ? 4 : 6)) fail(429, '图片处理中，请稍后重试');
    active++;
    try {
      const bytes = await readItem(id, true);
      const key = small ? createHash('sha256').update(bytes).digest('hex') : '';
      const cached = thumbs.get(key);
      if (cached) return reply.type('image/webp').header('X-Content-Type-Options', 'nosniff').send(cached);
      const edge = small ? 160 : 1600;
      let output: Buffer;
      try {
        const decoder = sharp(bytes, {limitInputPixels: 100_000_000, pages: 1, failOn: 'error'});
        const info = await decoder.metadata();
        if (!['jpeg', 'png', 'gif', 'webp', 'heif'].includes(info.format) ||
            info.width > 32768 || info.height > 32768) throw Error('unsupported image');
        output = await decoder.autoOrient()
          .resize(edge, edge, {fit: 'inside', withoutEnlargement: true})
          .webp({quality: small ? 74 : 88, effort: 2}).timeout({seconds: 8}).toBuffer();
      } catch {
        fail(415, '无法转换图片，请尝试打开原图');
      }
      if (small && output.length <= 65536) {
        if (thumbs.size >= 128) thumbs.delete(thumbs.keys().next().value!);
        thumbs.set(key, output);
      }
      return reply.type('image/webp').header('X-Content-Type-Options', 'nosniff').send(output);
    } finally { active--; }
  });

  app.post('/library', {bodyLimit: maxBytes * 4 / 3 + 65536}, async request => {
    const change = mutation.parse(request.body);
    if (change.action === 'upload') {
      if (change.data.length > maxBytes * 4 / 3) fail(413, '文件不能超过 12 MiB');
      const bytes = Buffer.from(change.data, 'base64');
      if (bytes.toString('base64') !== change.data) fail(400, '文件编码错误');
      const id = randomUUID();
      const image = /\.(png|jpe?g|gif|webp|heic|heif)$/i.test(change.name);
      db.transaction(() => {
        db.db.prepare('INSERT INTO library_items(id,name,created,image) VALUES(?,?,?,?)')
          .run(id, change.name, Date.now(), Number(image));
        db.db.prepare('INSERT INTO library_content(id,bytes) VALUES(?,?)').run(id, bytes);
      });
    } else if (change.action === 'favorite') {
      const result = db.db.prepare('UPDATE library_items SET starred=? WHERE id=? AND hidden=0')
        .run(change.favorite ? Date.now() : null, change.id);
      if (!result.changes) fail(404, '资料不存在');
    } else {
      db.transaction(() => {
        db.db.prepare('DELETE FROM library_items WHERE id=? AND message_id IS NULL').run(change.id);
        db.db.prepare('UPDATE library_items SET hidden=1, starred=NULL WHERE id=?').run(change.id);
      });
    }
    return {ok: true};
  });
}
