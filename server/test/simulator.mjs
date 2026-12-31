// Runs on the same macOS runner as Simulator. No real account or project.
import { createServer } from 'node:tls';
import { connect } from 'node:net';
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import { createApp } from '../dist/src/app.js';

const dir = process.argv[2];
const workspace = join(dir,'workspace');
mkdirSync(workspace);
writeFileSync(join(workspace,'demo.txt'),'sample');
let resolveApproval;
let steered = false;
const engine = {
  async run(input, emit) {
    emit({type:'thread',threadId:input.threadId || randomUUID()});
    if (input.prompt === '整段推送') {
      if(input.model!=='relay-demo'||input.effort!=='persistent')throw Error('Model or effort mismatch');
      emit({type:'delta',text:'收到。即使整段到达，也要逐字显示。👨‍👩‍👦 让我们检查输入、输出、换行和回复工具栏。\n\n**检查完成**'});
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
  async models(){return [{id:'local',efforts:['high'],isDefault:true},{id:'relay-demo',efforts:['high','persistent']}]},
  async history(){return []},async read(){return []},
  async interrupt(){},async steer(id,text){steered=text==='补充'},
  async approve(id,key,allow){if(allow && key==='confirm')resolveApproval()},
  close(){}
};
const {app,auth}=await createApp(join(dir,'data'),engine,[{name:'测试项目',id:'demo',root:workspace,writable:true}]);
await app.listen({host:'127.0.0.1',port:0});
const service=app.server.address().port;
const tls = createServer({cert:readFileSync(join(dir,'cert.pem')),key:readFileSync(join(dir,'key.pem'))},client=>{
  const target=connect(service,'127.0.0.1');
  client.on('error',()=>target.destroy());
  target.on('error',()=>client.destroy());
  client.on('close',()=>target.destroy());
  target.on('close',()=>client.destroy());
  client.pipe(target).pipe(client);
});
tls.listen(0,'127.0.0.1',()=>{
  writeFileSync(join(dir,'ready'),tls.address().port+' '+auth.issue()+'\n',{mode:0o600});
});
