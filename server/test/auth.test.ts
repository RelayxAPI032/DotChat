import { test, type TestContext } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtemp, readFile, readdir, rm, stat } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import Fastify from 'fastify';
import websocket from '@fastify/websocket';
import { Auth } from '../src/auth.js';

async function fixture(t: TestContext) {
  const dir = await mkdtemp(join(tmpdir(), 'dotchat-pair-'));
  const auth = new Auth(dir);
  const app = Fastify();
  t.after(async () => {
    await app.close();
    auth.close();
    await rm(dir, { recursive: true, force: true });
  });
  await app.register(websocket);
  auth.register(app);
  app.get('/health', async () => ({ ok: true }));
  app.get('/protected', async () => ({ ok: true }));
  app.get('/events', { websocket: true }, socket => {
    socket.on('message', () => socket.send('connected'));
  });
  await app.ready();
  const pair = (code: unknown) =>
    app.inject({ method: 'POST', url: '/pair', payload: { code } });
  const bearer = async (code: string) => {
    const response = await pair(code);
    assert.equal(response.statusCode, 200);
    assert.equal(response.headers['cache-control'], 'no-store');
    const { token } = response.json<{ token: string }>();
    assert.match(token, /^[\w-]{43}$/);
    return 'Bearer ' + token;
  };
  const cli = (...args: string[]) =>
    spawnSync(process.execPath, [fileURLToPath(new URL('../src/pair.js', import.meta.url)), ...args], {
      env: { ...process.env, DOTCHAT_DATA: dir }, encoding: 'utf8', timeout: 10_000,
    });
  return { dir, auth, app, pair, bearer, cli };
}

test('the two public routes are method-specific and protected HTTP and WebSocket routes require a device', async t => {
  const { app, auth, bearer } = await fixture(t);
  assert.equal((await app.inject('/health')).statusCode, 200);
  assert.equal((await app.inject({ method: 'POST', url: '/health' })).statusCode, 401);
  assert.equal((await app.inject('/pair')).statusCode, 401);
  assert.equal((await app.inject('/protected')).statusCode, 401);
  await assert.rejects(app.injectWS('/events'), /401/);
  const authorization = await bearer(auth.issue());
  assert.ok(auth.valid(authorization));
  assert.equal((await app.inject({ url: '/protected', headers: { authorization } })).statusCode, 200);
  const socket = await app.injectWS('/events', { headers: { authorization } });
  assert.equal(socket.readyState, socket.OPEN);
  socket.terminate();
  const logout = await app.inject({ method: 'POST', url: '/logout', headers: { authorization } });
  assert.deepEqual(logout.json(), { ok: true });
  assert.equal(auth.valid(authorization), false);
  await assert.rejects(app.injectWS('/events', { headers: { authorization } }), /401/);
});

test('a single pairing code is exchanged once and secrets never persist as plaintext', async t => {
  const { auth, pair, dir } = await fixture(t);
  const code = auth.issue();
  assert.match(code, /^\d{12}$/);
  const responses = await Promise.all([pair(code), pair(code)]);
  assert.deepEqual(responses.map(r => r.statusCode).sort(), [200, 401]);
  const token = responses.find(r => r.statusCode === 200)!.json<{ token: string }>().token;
  assert.equal(auth.list().length, 1);
  assert.equal(auth.valid(undefined), false);
  assert.equal(auth.valid(token), false);
  assert.equal(auth.valid('Bearer ' + token), true);
  if (process.platform !== 'win32') {
    assert.equal((await stat(join(dir, 'auth.sqlite'))).mode & 0o777, 0o600);
  }
  for (const file of await readdir(dir)) {
    if (file.endsWith('-shm')) continue;
    const bytes = await readFile(join(dir, file));
    assert.equal(bytes.includes(token), false);
    assert.equal(bytes.includes(code), false);
  }
});

test('codes can be replaced and expire exactly after 10 minutes', async t => {
  const { auth, pair, bearer } = await fixture(t);
  let now = Date.now();
  t.mock.method(Date, 'now', () => now);
  const old = auth.issue();
  const next = auth.issue();
  assert.equal((await pair(old)).statusCode, 401);
  now += 600_000;
  assert.equal((await pair(next)).statusCode, 401);
  const current = auth.issue();
  now += 599_999;
  assert.ok(auth.valid(await bearer(current.match(/.{4}/g)!.join(' '))));
});

test('pairing is bounded by payload size and attempts for each code', async t => {
  const { auth, pair, bearer } = await fixture(t);
  const code = auth.issue();
  assert.equal((await pair('0'.repeat(1100))).statusCode, 413);
  assert.equal((await pair(null)).statusCode, 401);
  assert.equal((await pair([code])).statusCode, 401);
  const other = (code[0] === '0' ? '1' : '0') + code.slice(1);
  for (let i = 0; i < 12; i++) {
    assert.equal((await pair(other)).statusCode, 401);
  }
  assert.equal((await pair(code)).statusCode, 401);
  assert.ok(auth.valid(await bearer(auth.issue())));
});

test('the CLI issues and revokes devices in the running server database without exposing tokens', async t => {
  const { auth, pair, bearer, cli, dir } = await fixture(t);
  for (const url of ['http://example.org', 'https://example.org/sub/', 'https://example.org/?example=a']) {
    assert.equal(cli(url).status, 1);
  }
  const qr = cli('https://example.org/');
  assert.equal(qr.status, 0);
  assert.match(qr.stdout, /^https:\/\/example.org$/m);
  const first = await bearer(qr.stdout.match(/^\d{12}$/m)![0]);
  const [{ id }] = auth.list();
  const second = await bearer(auth.issue());
  const listing = cli('--list');
  assert.ok(listing.stdout.includes(id));
  assert.equal(listing.stdout.includes(first.slice(7)), false);
  assert.equal(cli('--revoke', id).status, 0);
  assert.equal(auth.valid(first), false);
  assert.equal(auth.valid(second), true);
  const restarted = new Auth(dir);
  try {
    assert.ok(restarted.valid(second));
    const pending = restarted.issue();
    assert.equal(cli('--revoke-all').status, 0);
    assert.equal(restarted.valid(second), false);
    assert.equal((await pair(pending)).statusCode, 401);
    assert.deepEqual(auth.list(), []);
  } finally {
    restarted.close();
  }
});
