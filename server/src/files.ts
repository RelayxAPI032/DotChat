import type { FastifyInstance } from 'fastify';
import { constants, type Stats } from 'node:fs';
import { link, lstat, mkdir, open, opendir, rename, rmdir, unlink, type FileHandle } from 'node:fs/promises';
import { randomUUID } from 'node:crypto';
import { isAbsolute, join, resolve } from 'node:path';

export interface Project { id: string; name: string; root: string; writable: boolean }
export interface FileEntry { name: string; path: string; directory: boolean; size: number; modified: number }
type FileQuery = { projectId: string; path: string };
type FileChange = FileQuery & {
  action: 'write' | 'mkdir' | 'delete' | 'rename' | 'copy';
  destination?: string;
  overwrite?: boolean;
  data?: string;
  expectedModified?: number;
};

const maxBytes = 12 * 1024 * 1024;
const linux = process.platform === 'linux';
const safeFlags = (constants.O_NOFOLLOW ?? 0) | (constants.O_NONBLOCK ?? 0);
const privateNames = new Set([
  '.git', '.ssh', '.gnupg', '.aws', '.config', '.kube', '.docker', '.codex',
  '.npmrc', '.netrc', '.git-credentials', '.pypirc', '.envrc', '.vault',
]);
const protectedName = /^(?:\.env(?:$|[.-])|\.dotchat-|id_(?:rsa|dsa|ed25519|ecdsa)\b)|\.(?:p12|pfx|key|pem|mobileprovision|keystore|jks)(?:$|\.)/i;
const credentialConfig = /(?:^|[._-])(?:credentials?|secrets?|tokens?|service[_-]?account)(?:$|\.(?:json|ya?ml|toml|ini|txt|config|xml|plist|env)(?:$|[.~]))|^auth\.json(?:$|[.~])/i;

function fail(statusCode: number, message: string): never {
  throw Object.assign(new Error(message), { statusCode });
}

function validSegment(name: string): boolean {
  return Boolean(name) && !/[/\\:\u0000-\u001f\u007f]/u.test(name)
    && !/[\s.]$/u.test(name) && !protectedName.test(name)
    && !privateNames.has(name.toLowerCase()) && !credentialConfig.test(name)
    && !name.includes('\ufffd') && Buffer.byteLength(name) <= 255;
}

function parts(path: unknown, allowRoot = false): string[] {
  if (path === '' && allowRoot) return [];
  if (typeof path !== 'string' || !path || path.length > 4096) fail(400, '文件路径无效');
  const names = path.split('/');
  if (names.length > 128 || !names.every(validSegment)) fail(403, '路径受保护或无效');
  return names;
}

function codeOf(error: unknown): string | undefined {
  return (error as NodeJS.ErrnoException)?.code;
}

function safeEntry(info: Stats): boolean {
  return info.isDirectory() || (info.isFile() && info.nlink === 1);
}

async function inspect(path: string, optional = false): Promise<Stats | undefined> {
  try {
    const info = await lstat(path);
    if (!safeEntry(info)) fail(403, '不支持链接或特殊文件');
    return info;
  } catch (error) {
    if (optional && codeOf(error) === 'ENOENT') return undefined;
    throw error;
  }
}

// On the Linux server, pin each directory with a descriptor before descending.
// A concurrent symlink substitution cannot redirect a later read or write.
async function directory<T>(project: Project, names: string[], use: (dir: string) => Promise<T>): Promise<T> {
  if (!isAbsolute(project.root)) fail(500, '项目根目录未正确配置');
  let current = resolve(project.root);
  let anchor: FileHandle | undefined;
  try {
    for (let index = -1; index < names.length; index++) {
      const next = index === -1 ? current : join(current, names[index]!);
      if (linux) {
        const child = await open(next, constants.O_RDONLY | constants.O_DIRECTORY | safeFlags);
        const parent = anchor;
        anchor = child;
        current = '/proc/self/fd/' + child.fd;
        await parent?.close();
      } else {
        if (!(await inspect(next))?.isDirectory()) fail(400, '请选择文件夹');
        current = next;
      }
    }
    return await use(current);
  } finally {
    await anchor?.close();
  }
}

function withinParent<T>(project: Project, path: string, use: (file: string) => Promise<T>): Promise<T> {
  const names = parts(path);
  const leaf = names.pop()!;
  return directory(project, names, dir => use(join(dir, leaf)));
}

function checkFile(info: Stats | undefined): asserts info is Stats {
  if (!info || !info.isFile()) fail(400, '请选择普通文件');
  if (!safeEntry(info)) fail(403, '不支持文件链接');
  if (info.size > maxBytes) fail(413, '文件不能超过 12 MiB');
}

/** For server-internal references. Revalidate at use time if storing across turns. */
export async function resolveFile(project: Project, path: string): Promise<string> {
  return withinParent(project, path, async file => {
    checkFile(await inspect(file));
    return resolve(project.root, path);
  });
}

async function read(file: string): Promise<Buffer> {
  checkFile(await inspect(file));
  const handle = await open(file, constants.O_RDONLY | safeFlags);
  try {
    const initial = await handle.stat();
    checkFile(initial);
    const bytes = Buffer.allocUnsafe(initial.size);
    let offset = 0;
    while (offset < bytes.length) {
      const { bytesRead } = await handle.read(bytes, offset, bytes.length - offset, offset);
      if (!bytesRead) break;
      offset += bytesRead;
    }
    const final = await handle.stat();
    if (offset !== initial.size || final.size !== offset || initial.mtimeMs !== final.mtimeMs) {
      fail(409, '读取时文件已更改，请重新打开');
    }
    return bytes;
  } finally {
    await handle.close();
  }
}

// Library references must go through the same descriptor-pinned read as /file.
export function readProjectFile(project: Project, path: string): Promise<Buffer> {
  return withinParent(project, path, read);
}

async function list(project: Project, path = ''): Promise<FileEntry[]> {
  return directory(project, parts(path, true), async dir => {
    const entries: FileEntry[] = [];
    const batch: string[] = [];
    const flush = async () => {
      // Bound metadata I/O for large folders and drain all outstanding reads
      // before releasing the directory descriptor, including on errors.
      const results = await Promise.allSettled(batch.map(name => lstat(join(dir, name))));
      for (const [index, result] of results.entries()) {
        if (result.status === 'rejected') {
          if (codeOf(result.reason) === 'ENOENT') continue;
          throw result.reason;
        }
        const name = batch[index]!;
        const info = result.value;
        if (!safeEntry(info)) continue;
        entries.push({
          name, path: path ? path + '/' + name : name,
          size: info.isDirectory() ? 0 : info.size, modified: Math.floor(info.mtimeMs),
          directory: info.isDirectory(),
        });
        if (entries.length > 10000) fail(413, '此目录项目过多，请先整理到子目录');
      }
      batch.length = 0;
    };
    for await (const item of await opendir(dir)) {
      if (!validSegment(item.name) || !(item.isFile() || item.isDirectory())) continue;
      batch.push(item.name);
      if (batch.length === 32) await flush();
    }
    if (batch.length > 0) await flush();
    return entries.sort((a, b) => Number(b.directory) - Number(a.directory) || a.name.localeCompare(b.name));
  });
}

function decode(data: unknown): Buffer {
  if (typeof data !== 'string' || data.length % 4 !== 0) fail(400, '文件数据无效');
  if (data.length > maxBytes * 4 / 3) fail(413, '文件不能超过 12 MiB');
  const bytes = Buffer.from(data, 'base64');
  if (bytes.toString('base64') !== data) fail(400, '文件数据无效');
  return bytes;
}

function checkVersion(current: Stats | undefined, expected?: number): void {
  if (expected !== undefined && (!current || Math.floor(current.mtimeMs) !== expected)) {
    fail(409, '服务器文件已更改，请刷新后重试');
  }
}

async function write(file: string, bytes: Buffer, overwrite = false, expected?: number): Promise<void> {
  const current = await inspect(file, true);
  checkVersion(current, expected);
  if (current && (!overwrite || !current.isFile())) fail(409, '目标已存在');
  const temporary = join(file, '..', '.dotchat-' + randomUUID());
  const handle = await open(temporary, 'wx', 0o600);
  try {
    try {
      await handle.writeFile(bytes);
      if (current) await handle.chmod(current.mode & 0o777);
    } finally {
      await handle.close();
    }
    if (current) {
      checkVersion(await inspect(file, true), expected);
      await rename(temporary, file);
    } else {
      await link(temporary, file);
    }
  } finally {
    await unlink(temporary).catch(error => {
      if (codeOf(error) !== 'ENOENT') throw error;
    });
  }
}

async function change(project: Project, body: FileChange): Promise<void> {
  if (!project.writable) fail(403, '项目为只读');
  if (body.overwrite !== undefined && typeof body.overwrite !== 'boolean') fail(400, '覆盖参数无效');
  await withinParent(project, body.path, async file => {
    if (body.action === 'write') return write(file, decode(body.data), body.overwrite, body.expectedModified);
    if (body.action === 'mkdir') { await mkdir(file, { mode: 0o700 }); return; }
    const source = await inspect(file);
    checkVersion(source, body.expectedModified);
    if (body.action === 'delete') {
      if (source?.isDirectory()) await rmdir(file);
      else await unlink(file);
      return;
    }
    if (body.action !== 'rename' && body.action !== 'copy') fail(400, '不支持此操作');
    if (!body.destination || body.path === body.destination) fail(400, '请选择其他目标路径');
    await withinParent(project, body.destination, async destination => {
      if (body.action === 'copy') {
        await write(destination, await read(file), body.overwrite);
        return;
      }
      // Rename is never an implicit overwrite, even for empty directories.
      if (await inspect(destination, true)) fail(409, '目标已存在');
      await rename(file, destination);
    });
  });
}

export function fileRoutes(app: FastifyInstance, projects: Project[]): void {
  function lookup(query: FileQuery): Project {
    return projects.find(project => project.id === query?.projectId) ?? fail(404, '项目不存在');
  }

  async function respond<T>(work: () => Promise<T>): Promise<T> {
    try { return await work(); }
    catch (error) {
      if ((error as { statusCode?: number })?.statusCode) throw error;
      switch (codeOf(error)) {
        case 'ENOENT': fail(404, '文件不存在');
        case 'EEXIST': fail(409, '目标已存在');
        case 'ENOTEMPTY': fail(409, '仅可删除空文件夹');
        case 'EACCES': case 'EPERM': case 'EROFS': case 'ELOOP': case 'ENOTDIR':
          fail(403, '无法访问此路径');
        case 'EINVAL': case 'ENAMETOOLONG': case 'EXDEV': fail(400, '目标路径无效');
        default: fail(500, '服务器文件操作失败');
      }
    }
  }

  app.get<{ Querystring: FileQuery }>('/files', (request, reply) => {
    reply.header('Cache-Control', 'no-store');
    return respond(() => list(lookup(request.query), request.query.path));
  });
  app.get<{ Querystring: FileQuery }>('/file', async (request, reply) => {
    const { query } = request;
    const bytes = await respond(() => readProjectFile(lookup(query), query.path));
    return reply.header('Cache-Control', 'no-store').header('X-Content-Type-Options', 'nosniff')
      .type('application/octet-stream').send(bytes);
  });

  // Serialize mutations per project so simultaneous clients cannot both pass a version check.
  const pending = new Map<string, Promise<void>>();
  app.post<{ Body: FileChange }>('/file', { bodyLimit: maxBytes * 4 / 3 + 65536 }, async request => {
    const project = lookup(request.body);
    const before = pending.get(project.id) ?? Promise.resolve();
    const task = before.catch(() => undefined).then(() => respond(() => change(project, request.body)));
    pending.set(project.id, task);
    try { await task; }
    finally { if (pending.get(project.id) === task) pending.delete(project.id); }
    return { ok: true };
  });
}
