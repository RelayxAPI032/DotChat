import {readFileSync,existsSync} from 'node:fs';
import {resolve} from 'node:path';
import {createApp} from './app.js';
import {Codex} from './codex.js';

process.umask(0o077);
const dir=resolve(process.env.DOTCHAT_DATA||'data');
const config=process.env.DOTCHAT_PROJECTS||resolve(dir,'projects.json');
const projects=process.env.DOTCHAT_PROJECTS||existsSync(config)?JSON.parse(readFileSync(config,'utf8')):[];
const models=(process.env.DOTCHAT_MODELS||'').split(',').map(m=>m.trim()).filter(Boolean);
const {app}=await createApp(dir,new Codex(process.env.CODEX_BIN||'codex'),projects,models);
const address=await app.listen({host:'127.0.0.1',port:Number(process.env.PORT||8787)});
console.log('DotChat listening on',address);
for(const signal of ['SIGINT','SIGTERM'])process.once(signal,()=>void app.close());
