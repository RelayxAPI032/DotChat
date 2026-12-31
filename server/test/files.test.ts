import { test, type TestContext } from 'node:test';
import assert from 'node:assert/strict';
import { link, mkdir, mkdtemp, readFile, rm, symlink, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import Fastify from 'fastify';
import { fileRoutes, resolveFile, type FileEntry } from '../src/files.js';

const data = (value: string) => Buffer.from(value).toString('base64');

async function fixture(t: TestContext) {
  const base = await mkdtemp(join(tmpdir(), 'dotchat-test-'));
  const root = join(base, 'workspace');
  await mkdir(root);
  const project = { id: 'p', root, name: '项目', writable: true };
  const app = Fastify();
  t.after(async () => {
    await app.close();
    await rm(base, { force: true, recursive: true });
  });
  fileRoutes(app, [project, { ...project, id: 'ro', writable: false }]);
  const get = (path: string, route = '/file', projectId = 'p') =>
    app.inject({ method: 'GET', url: route, query: { path, projectId } });
  const post = (path: string, action: string, options: object = {}) =>
    app.inject({ method: 'POST', url: '/file', payload: { projectId: 'p', path, action, ...options } });
  return { base, root, project, app, get, post };
}

test('list, read, edit, copy, move, delete and attach a UTF-8 filename', async t => {
  const { app, root, get, post, project } = await fixture(t);
  assert.equal((await post('资料', 'mkdir')).statusCode, 200);
  const path = '资料/说明 1.md';
  const original = '# 你好 🌍';
  assert.deepEqual((await post(path, 'write', { data: data(original) })).json(), { ok: true });
  assert.equal((await resolveFile(project, path)), join(root, path));
  const folders = (await app.inject('/files?projectId=p')).json<FileEntry[]>();
  assert.equal(folders[0]?.name, '资料');
  assert.equal(folders[0]?.directory, true);
  const first = (await get('资料', '/files')).json<FileEntry[]>()[0]!;
  assert.equal(first.path, path);
  assert.equal(first.size, Buffer.byteLength(original));
  assert.equal((await get(path)).body, original);
  assert.equal((await post(path, 'write', { data: data('new') })).statusCode, 409);
  assert.equal((await post(path, 'write', { data: data('new'), overwrite: true, expectedModified: 0 })).statusCode, 409);
  assert.equal((await get(path)).body, original);
  assert.equal((await post(path, 'write', { data: data('new'), overwrite: true, expectedModified: first.modified })).statusCode, 200);
  assert.equal((await post(path, 'copy', { destination: 'copy.md' })).statusCode, 200);
  assert.equal((await post(path, 'rename', { destination: 'copy.md' })).statusCode, 409);
  assert.equal((await post(path, 'rename', { destination: '资料/重命名.md' })).statusCode, 200);
  assert.equal((await get('copy.md')).body, 'new');
  assert.equal((await get(path)).statusCode, 404);
  assert.equal((await post('资料', 'delete')).statusCode, 409);
  assert.equal((await post('资料/重命名.md', 'delete')).statusCode, 200);
  assert.equal((await post('资料', 'delete')).statusCode, 200);
});

test('enforces read-only permissions, explicit destinations, and protected path segments', async t => {
  const { get, post, root, project } = await fixture(t);
  await writeFile(join(root, 'file'), 'content');
  await writeFile(join(root, '.env.local'), 'private');
  assert.equal((await get('file', '/file', 'ro')).body, 'content');
  assert.equal((await get('', '/files', 'missing')).statusCode, 404);
  for (const action of ['mkdir', 'write', 'rename', 'delete', 'copy']) {
    assert.equal((await post('file', action, { projectId: 'ro' })).statusCode, 403);
  }
  for (const path of ['../other', 'a/../file', '\\server', '/root', 'C:/tmp', 'a//b', '.ssh/config',
    '.env.local', 'x/.codex/auth.json', '.git/config', 'creds.pem', 'id_ed25519', '.npmrc',
    'service-account.json', 'client_secret.json', 'auth.json', '.']) {
    await assert.rejects(resolveFile(project, path), { statusCode: 403 });
    assert.equal((await get(path)).statusCode, 403, path);
    assert.equal((await post(path, 'mkdir')).statusCode, 403, path);
    assert.equal((await post('file', 'copy', { destination: path })).statusCode, 403, path);
  }
  assert.deepEqual((await get('', '/files')).json<FileEntry[]>().map(entry => entry.path), ['file']);
  assert.equal((await post('', 'delete')).statusCode, 400);
  assert.equal((await post('bad', 'write', { data: '??ab' })).statusCode, 400);
  assert.equal((await post('file', 'write', { overwrite: 'false', data: 'YQ==' })).statusCode, 400);
  assert.equal((await get('file')).body, 'content');
  assert.equal((await post('auth.ts', 'write', { data: '' })).statusCode, 200);
  assert.equal((await get('auth.ts')).body, '');
});

test('excludes hardlinks and linked directories from listing, reading and mutation', async t => {
  const { root, base, get, post } = await fixture(t);
  const outside = join(base, 'outside');
  await mkdir(outside);
  await writeFile(join(outside, 'sample'), 'outside');
  await link(join(outside, 'sample'), join(root, 'alias'));
  await symlink(outside, join(root, 'linked'), process.platform === 'win32' ? 'junction' : 'dir');
  if (process.platform !== 'win32') {
    await symlink(join(outside, 'sample'), join(root, 'link'));
    assert.equal((await get('link')).statusCode, 403);
  }
  assert.deepEqual((await get('', '/files')).json(), []);
  assert.equal((await get('linked', '/files')).statusCode, 403);
  for (const path of ['alias', 'linked/sample']) {
    assert.equal((await get(path)).statusCode, 403);
    assert.equal((await post(path, 'write', { data: data('edited'), overwrite: true })).statusCode, 403);
    assert.equal((await post(path, 'delete')).statusCode, 403);
  }
  assert.equal(await readFile(join(outside, 'sample'), 'utf8'), 'outside');
});

test('limits file size and handles concurrent creates atomically', async t => {
  const { root, get, post, project } = await fixture(t);
  const outcomes = await Promise.all(['a', 'b'].map(text => post('test', 'write', { data: data(text) })));
  assert.deepEqual(outcomes.map(o => o.statusCode).sort(), [200, 409]);
  const oversized = Buffer.alloc(12 * 1024 * 1024 + 1);
  await writeFile(join(root, 'oversized'), oversized);
  await assert.rejects(resolveFile(project, 'oversized'), { statusCode: 413 });
  assert.equal((await get('oversized')).statusCode, 413);
  assert.equal((await post('oversized', 'copy', { destination: 'copy' })).statusCode, 413);
  assert.equal((await post('upload', 'write', { data: oversized.toString('base64') })).statusCode, 413);
  assert.equal((await get('upload')).statusCode, 404);
  const exact = oversized.subarray(1);
  exact[exact.length - 1] = 64;
  assert.equal((await post('upload', 'write', { data: exact.toString('base64') })).statusCode, 200);
  assert.deepEqual((await get('upload')).rawPayload, exact);
});

test('lists folders before files without skipping entries across batches', async t => {
  const { root, get } = await fixture(t);
  await mkdir(join(root, 'auth'));
  await Promise.all(Array.from({ length: 82 }, (_, i) => writeFile(join(root, 'file +' + i + '.ts'), String(i))));
  const files = (await get('', '/files')).json<FileEntry[]>();
  assert.equal(files[0]?.path, 'auth');
  assert.equal(files.length, 83);
  assert.equal(new Set(files.map(entry => entry.path)).size, 83);
  assert.equal((await get('file +2.ts')).body, '2');
});
