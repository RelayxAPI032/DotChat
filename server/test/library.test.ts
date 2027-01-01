import { test, type TestContext } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import sharp from 'sharp';
import { link, mkdir, mkdtemp, readFile, realpath, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createApp } from '../src/app.js';
import { Database, message } from '../src/database.js';
import type { CodexEngine } from '../src/types.js';

const engine: CodexEngine = {
  async run() { assert.fail('library operations must not start a model turn'); },
  async interrupt() {}, async approve() {}, async steer() {}, close() {},
  async history() { return []; }, async read() { return []; }, async models() { return []; },
};
const encode = (text: string) => Buffer.from(text).toString('base64');

async function setup(t: TestContext, seed?: (db: Database) => void) {
  const root = await realpath(await mkdtemp(join(tmpdir(), 'dotchat-library-')));
  const data = join(root, 'data'), project = join(root, 'work');
  await mkdir(data);
  await mkdir(project);
  if (seed) {
    const previous = new Database(data);
    try { seed(previous); } finally { previous.close(); }
  }
  const projects = [{id: 'p', root: project, name: '项目'}];
  const {app, auth, turns} = await createApp(data, engine, projects);
  t.after(async () => {
    if (turns.db.db.isOpen) await app.close();
    await rm(root, {recursive: true, force: true});
  });
  const pair = await app.inject({method: 'POST', url: '/pair', payload: {code: auth.issue()}});
  const headers = {authorization: 'Bearer ' + pair.json().token};
  const get = (url: string) => app.inject({url, headers});
  const post = (payload: object, url = '/library') => app.inject({method: 'POST', url, payload, headers});
  return {app, get, post, data, project, headers, projects, db: turns.db};
}

test('library requires pairing, validates uploads, stores independent files and paginates a stable order', async t => {
  const {app, get, post, db} = await setup(t);
  const file = {action: 'upload', name: '夏日.JPG', data: encode('image')};
  assert.equal((await app.inject({url: '/library'})).statusCode, 401);
  assert.equal((await app.inject({url: '/library/file?id=x'})).statusCode, 401);
  assert.equal((await app.inject({method: 'POST', url: '/library', payload: file})).statusCode, 401);
  for (const url of ['/library?filter=bad', '/library?cursor=bad', '/library/file?id=x&path=other']) {
    assert.equal((await get(url)).statusCode, 400);
  }
  for (const invalid of [{name: '../escape'}, {data: 'invalid'}, {path: '/other'}, {name: ' '}]) {
    assert.equal((await post({...file, ...invalid})).statusCode, 400);
  }
  assert.equal((await post({...file, data: 'A'.repeat(16 * 1024 * 1024 + 4)})).statusCode, 413);
  assert.deepEqual((await post(file)).json(), {ok: true});
  const [item] = (await get('/library?filter=images&q=jpg')).json().items;
  assert.equal(item.name, file.name);
  assert.equal(item.chatId, undefined);
  assert.equal(item.image, true);
  const download = await get('/library/file?id=' + item.id);
  assert.equal(download.body, 'image');
  assert.equal(download.headers['cache-control'], 'no-store');
  assert.equal(download.headers['x-content-type-options'], 'nosniff');
  for (let i = 0; i < 33; i++) {
    assert.equal((await post({...file, name: 'notes-' + i + '.txt'})).statusCode, 200);
  }
  db.db.exec('UPDATE library_items SET created=12345');
  const first = (await get('/library?filter=all')).json();
  assert.equal(first.items.length, 30);
  await post({...file, name: 'later.txt'});
  const second = (await get('/library?filter=all&cursor=' + encodeURIComponent(first.next))).json();
  assert.equal(second.items.length, 4);
  assert.equal(second.next, undefined);
  assert.equal(new Set([...first.items, ...second.items].map(entry => entry.id)).size, 34);
  assert.deepEqual((await post({action: 'favorite', id: item.id, favorite: true})).json(), {ok: true});
  assert.equal((await get('/library?filter=favorites')).json().items[0].favorite, true);
  await post({action: 'favorite', id: item.id, favorite: false});
  assert.deepEqual((await get('/library?filter=favorites')).json().items, []);
  assert.deepEqual((await post({action: 'remove', id: item.id})).json(), {ok: true});
  assert.equal((await get('/library/file?id=' + item.id)).statusCode, 404);
  assert.equal(db.db.prepare('SELECT 1 FROM library_content WHERE id=?').get(item.id), undefined);
});

test('message uploads, generated images and original project files retain their separate lifetimes', async t => {
  const {get, post, project, db} = await setup(t);
  await mkdir(join(project, 'assets'));
  const original = join(project, 'assets', 'note.txt');
  await writeFile(original, 'workspace');
  await writeFile(join(project, 'assets', 'photo.jpg'), 'photo');
  const id = randomUUID(), requestId = randomUUID(), assistantId = randomUUID();
  const payload = {
    id, requestId, assistantId, projectId: 'p', prompt: '春日画报',
    attachments: [
      {name: 'notes.txt', data: encode('private')},
      {name: 'note.txt', path: 'assets/note.txt'},
      {name: 'photo.jpg', path: 'assets/photo.jpg'},
    ],
    image: {name: 'picture.png', data: encode('result')},
  };
  assert.equal((await post(payload, '/image-message')).statusCode, 200);
  assert.equal((await post(payload, '/image-message')).statusCode, 200);
  const items: {id: string; name: string; chatId?: string}[] = (await get('/library')).json().items;
  assert.equal(items.length, 4);
  assert.ok(items.every(item => item.chatId === id));
  assert.equal((await get('/library?filter=images')).json().items.length, 2);
  assert.equal((await get('/library?q=picture')).json().items[0].title, payload.prompt);
  const find = (name: string) => items.find(item => item.name === name)!.id;
  const download = (name: string) => get('/library/file?id=' + find(name));
  assert.equal((await download('picture.png')).body, 'result');
  assert.equal((await download('notes.txt')).body, 'private');
  await post({id, projectId: '', title: '改名后的对话'}, '/chat');
  const byTitle = await get('/library?q=' + encodeURIComponent(payload.prompt));
  assert.deepEqual(byTitle.json().items.map((row: {name: string}) => row.name), ['picture.png']);
  assert.equal((await download('note.txt')).body, 'workspace');
  assert.equal((await download('photo.jpg')).body, 'photo');
  await link(original, join(project, 'alias.txt'));
  assert.equal((await download('note.txt')).statusCode, 403);
  await post({action: 'favorite', id: find('picture.png'), favorite: true});
  await post({action: 'remove', id: find('picture.png')});
  assert.equal((await download('picture.png')).statusCode, 404);
  assert.deepEqual((await get('/library?filter=favorites')).json().items, []);
  assert.equal((await get('/upload?chatId=' + id + '&messageId=' + assistantId + '&index=0')).body, 'result');
  await post({id, delete: true}, '/chat');
  assert.deepEqual((await get('/library')).json().items, []);
  assert.equal(db.db.prepare('SELECT 1 FROM library_items').get(), undefined);
  assert.equal(await readFile(original, 'utf8'), 'workspace');
});

test('thumbnails and previews decode actual image turns and uploads while retaining private originals', async t => {
  const {app, get, post, project} = await setup(t);
  const input = await sharp({create: {width: 2400, height: 1200, channels: 3, background: 'blue'}}).png().toBuffer();
  const data = input.toString('base64');
  await writeFile(join(project, 'photo.png'), input);
  const id = randomUUID(), assistantId = randomUUID();
  const turn = {id, requestId: randomUUID(), assistantId, projectId: 'p', prompt: '画一张蓝色的图',
    attachments: [{name:'参考图.png', data}, {name:'photo.png', path:'photo.png'}],
    image: {name:'生成图像.png', data}};
  assert.equal((await post(turn, '/image-message')).statusCode, 200);
  assert.equal((await post({action:'upload', name:'单独上传.png', data})).statusCode, 200);
  const items = (await get('/library?filter=images')).json().items;
  assert.equal(items.length, 4);
  const url = (key: string, size = 'thumb') => '/library/image?id=' + key + '&size=' + size;
  assert.equal((await app.inject({url:url(items[0].id)})).statusCode, 401);
  assert.equal((await get(url(items[0].id, 'unbounded'))).statusCode, 400);
  for (const item of items) {
    const thumb = await get(url(item.id));
    assert.equal(thumb.statusCode, 200);
    assert.equal(thumb.headers['content-type'], 'image/webp');
    assert.equal(thumb.headers['cache-control'], 'no-store');
    const info = await sharp(thumb.rawPayload).metadata();
    assert.deepEqual([info.width, info.height], [160, 80]);
    const preview = await get(url(item.id, 'preview'));
    const large = await sharp(preview.rawPayload).metadata();
    assert.deepEqual([large.width, large.height], [1600, 800]);
    assert.deepEqual((await get('/library/file?id=' + item.id)).rawPayload, input);
    if (item.name === 'photo.png') {
      await rm(join(project, 'photo.png'));
      assert.notEqual((await get(url(item.id))).statusCode, 200);
    }
    await post({action:'remove', id:item.id});
    assert.equal((await get(url(item.id))).statusCode, 404);
  }
  await post({action:'upload', name:'损坏.png', data:encode('broken')});
  const [broken] = (await get('/library')).json().items;
  assert.equal((await get(url(broken.id))).statusCode, 415);
});

test('backfill reads old attachments once, preserves removal and never guesses a historical workspace path', async t => {
  const legacy = message('user', '旧版');
  legacy.files = ['old.txt', 'other.txt'];
  const {app, data, headers, projects, project, get, post} = await setup(t, db => {
    db.save({...db.get('dots')!, projectId: 'p'});
    db.put('dots', legacy);
  });
  await writeFile(join(project, 'old.txt'), 'unrelated');
  await writeFile(join(project, 'other.txt'), 'unrelated');
  const [first, other] = (await get('/library?filter=all')).json().items;
  assert.equal(first.chatId, 'dots');
  await post({action: 'remove', id: first.id});
  await post({action: 'favorite', id: other.id, favorite: true});
  await app.close();
  const restarted = await createApp(data, engine, projects);
  try {
    const response = await restarted.app.inject({url: '/library', headers});
    assert.deepEqual(response.json().items, [{...other, favorite: true}]);
    const file = await restarted.app.inject({url: '/library/file?id=' + other.id, headers});
    assert.equal(file.statusCode, 404);
  } finally { await restarted.app.close(); }
});
