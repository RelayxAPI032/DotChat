// Runs on the same macOS runner as Simulator. No real account or project.
import { createServer } from 'node:tls';
import { createServer as createHTTPS } from 'node:https';
import { crc32, deflateSync } from 'node:zlib';
import { once } from 'node:events';
import { connect } from 'node:net';
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import { createApp } from '../dist/src/app.js';
import { message } from '../dist/src/database.js';

const dir = process.argv[2];
const workspace = join(dir,'workspace');
mkdirSync(workspace);
writeFileSync(join(workspace,'demo.txt'),'sample');
let resolveApproval;
let steered = false;
const resumeLongReply = new Map();
const engine = {
  async title({model}) {
    if (!['codex-review', 'relay-demo'].includes(model)) throw Error('Wrong title model');
    return '资料库联调';
  },
  async run(input, emit) {
    emit({type:'thread',threadId:input.threadId || randomUUID()});
    if (input.prompt === '模拟网页回复') {
      emit({type:'tool',text:'不应进入 Dot 气泡'});
      emit({type:'diff',text:'不应进入 Dot 气泡'});
      emit({type:'visit',url:'https://example.org/news?sample=hidden'});
      emit({type:'delta',text:'已查阅活动页面。'});
    } else if (input.prompt === '模拟长回复') {
      const section = '**实时进度** 👨‍👩‍👦 持续更新中文内容\n\n|项目|结果|\n|---|---|\n|键盘输入|正常|\n\n';
      const resume = Promise.withResolvers();
      resumeLongReply.set(input.id, resume);
      for (let i = 1; i <= 16; i++) {
        if (!input.finalOnly) {
          emit({type:'tool',text:'读取项目文件\n'.repeat(320)});
          emit({type:'diff',text:'- 旧内容\n+ 新内容\n'.repeat(4096) + '+ ' + i});
          emit({type:'usage',text:i+' tokens'});
        }
        emit({type:'delta',text:section.repeat(input.finalOnly ? 6 : 80)});
        await delay(60);
      }
      // Keep this turn open until the simulator types into the live composer.
      await resume.promise;
      resumeLongReply.delete(input.id);
      emit({type:'delta',text:'**长回复结束**'});
    } else if (input.prompt === '长回复后追问') {
      emit({type:'delta',text:'已收到追问。'});
    } else if (input.prompt === '整段推送') {
      if(input.model!=='relay-demo'||input.effort!=='persistent')throw Error('Model or effort mismatch');
      emit({type:'delta',text:'收到。即使整段到达，也要逐字显示。👨‍👩‍👦 让我们检查输入、输出、换行和回复工具栏。\n\n**检查完成**'});
    } else if (input.prompt.startsWith('周日的安排是什么？')) {
      const refs=JSON.parse(input.prompt.split('\n\n附件路径：')[1]);
      if (refs.length !== 1 || !refs[0].endsWith('/计划.txt')) throw Error('Missing library document');
      const lines=readFileSync(refs[0],'utf8').split('\n');
      emit({type:'delta',text:lines[1]});
    } else if (input.prompt === '测试审批') {
      if (!input.threadId || !steered) throw Error('Missing thread or instruction');
      emit({type:'approval',id:'confirm',text:'确认模拟操作？'});
      await new Promise(resolve=>{resolveApproval=resolve});
      emit({type:'delta',text:'已确认'});
    } else {
      emit({type:'delta',text:'检查中'});
      for(let i=0;i<100 && !steered;i++)await delay(100);
      await delay(1000);
      emit({type:'delta',text:'，检查完成。'});
    }
  },
  async apps(){return [{id:'sample',name:'测试插件',description:'供模拟器验证',isAccessible:true,isEnabled:true}]},
  async models(){return [{id:'local',efforts:['high'],isDefault:true},{id:'relay-demo',efforts:['high','persistent']}]},
  async history(){return []},async read(){return []},
  async interrupt(){},
  async steer(id,text){
    if (text === '继续输出') resumeLongReply.get(id)?.resolve();
    else steered=text==='补充';
  },
  async approve(id,key,allow){if(allow && key==='confirm')resolveApproval()},
  close(){}
};
const {app,auth,turns}=await createApp(join(dir,'data'),engine,[{name:'测试项目',id:'demo',root:workspace,writable:true}]);
for (let i = 0; i < 24; i++) {
  turns.db.put('dots', message(i % 2 ? 'assistant' : 'user', '历史消息' + i));
}
await app.listen({host:'127.0.0.1',port:0});
const service=app.server.address().port;
const credentials = {cert:readFileSync(join(dir,'cert.pem')),key:readFileSync(join(dir,'key.pem'))};
const tls = createServer(credentials,client=>{
  const target=connect(service,'127.0.0.1');
  client.on('error',()=>target.destroy());
  target.on('error',()=>client.destroy());
  client.on('close',()=>target.destroy());
  target.on('close',()=>client.destroy());
  client.pipe(target).pipe(client);
});

// Real 4096 x 3072 RGB PNG, 36 MiB without compression. No third-party API,
// photos, provider credentials or generated fixture files are needed.
function largePNG() {
  const uint32=n=>{const b=Buffer.alloc(4);b.writeUInt32BE(n);return b};
  function chunk(name,bytes) {
    const type=Buffer.from(name);
    return Buffer.concat([uint32(bytes.length),type,bytes,uint32(crc32(bytes,crc32(type)))]);
  }
  const width=4096,height=3072,stride=width*3+1;
  const rows=Buffer.alloc(stride*height);
  for(let y=0;y<height;y++)rows.fill((y>>4)&255,y*stride+1,(y+1)*stride);
  const header=Buffer.concat([uint32(width),uint32(height),Buffer.from([8,2,0,0,0])]);
  return Buffer.concat([Buffer.from('89504e470d0a1a0a','hex'),chunk('IHDR',header),
    chunk('IDAT',deflateSync(rows,{level:0})),chunk('IEND',Buffer.alloc(0))]);
}
let picture;
let generations=0,downloads=0;
const provider=createHTTPS(credentials,async(req,res)=>{
  try {
    if(req.method==='POST' && req.url?.startsWith('/v1/images/')) {
      const body=[];
      for await(const part of req)body.push(part);
      if(!req.headers.authorization){res.writeHead(401).end();return}
      res.setHeader('Content-Type','application/json');
      picture ??= largePNG();
      if(req.url==='/v1/images/edits') {
        if(!Buffer.concat(body).includes('Content-Type: image/jpeg')){res.writeHead(400).end();return}
        // Exercise both JSON escapes and a data URL spanning many chunks.
        const encoded=picture.toString('base64').replaceAll('/','\\/');
        res.end('{"data":[{"url":"data:image/png;base64,'+encoded+'"}]}');
        return;
      }
      const {prompt}=JSON.parse(Buffer.concat(body));
      if(prompt==='内嵌大图'){
        res.end(JSON.stringify({data:[{b64_json:picture.toString('base64')}]}));
        return;
      }
      if(++generations!==1){res.writeHead(409).end();return}
      res.end(JSON.stringify({data:[{url:'https://127.0.0.1:'+provider.address().port+'/download'}]}));
      return;
    }
    if(req.url==='/download' && !req.headers.authorization && picture){
      if(++downloads===1){res.writeHead(503).end();return}
      res.setHeader('Content-Type','image/png');
      // Use chunked transfer to exercise the running byte count.
      res.write(picture.subarray(0,1024));
      res.end(picture.subarray(1024));
      return;
    }
    res.writeHead(400).end();
  } catch {res.destroy()}
});
provider.listen(0,'127.0.0.1');
await once(provider,'listening');
tls.listen(0,'127.0.0.1',()=>{
  writeFileSync(join(dir,'ready'),tls.address().port+' '+auth.issue()+' '+provider.address().port+'\n',{mode:0o600});
});
