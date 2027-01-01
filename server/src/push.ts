import {createPrivateKey,sign} from 'node:crypto';
import {readFileSync,statSync} from 'node:fs';
import {connect} from 'node:http2';
import {isAbsolute} from 'node:path';
import type {FastifyInstance} from 'fastify';
import {z} from 'zod';
import type {Auth} from './auth.js';

export interface Provider {
  topic:string;
  environment:string;
  send(token:string):Promise<number>;
}

// Configuration is optional. Never expose provider credentials to a paired client.
export function appleProvider(env:NodeJS.ProcessEnv):Provider|undefined {
  const path=env.DOTCHAT_APNS_KEY_FILE;
  if(!path)return;
  const team=env.DOTCHAT_APNS_TEAM_ID, kid=env.DOTCHAT_APNS_KEY_ID;
  const topic=env.DOTCHAT_APNS_TOPIC, environment=env.DOTCHAT_APNS_ENV;
  if(!team||!kid||!topic||!isAbsolute(path)||!/^[A-Z0-9]{10}$/.test(team)||!/^[A-Z0-9]{10}$/.test(kid)||
      !/^[a-zA-Z0-9.-]{3,255}$/.test(topic)||(environment!=='production'&&environment!=='sandbox'))
    throw Error('请检查 APNs 配置');
  const info=statSync(path);
  if(!info.isFile()||(info.mode&0o077)!==0)throw Error('请限制 APNs 密钥文件权限');
  const key=createPrivateKey(readFileSync(path));
  if(key.asymmetricKeyDetails?.namedCurve!=='prime256v1')throw Error('APNs 密钥格式错误');
  const origin=environment==='sandbox'?'https://api.sandbox.push.apple.com':'https://api.push.apple.com';
  let issued=0,jwt='';
  function bearer(){
    const now=Math.floor(Date.now()/1000);
    if(!jwt||now-issued>=3000||now<issued){
      const encode=(data:object)=>Buffer.from(JSON.stringify(data)).toString('base64url');
      const input=encode({alg:'ES256',kid})+'.'+encode({iss:team,iat:now});
      jwt=input+'.'+sign('sha256',Buffer.from(input),{key,dsaEncoding:'ieee-p1363'}).toString('base64url');
      issued=now;
    }
    return 'bearer '+jwt;
  }
  return {topic,environment,send(token){
    return new Promise<number>((resolve,reject)=>{
      const authorization=bearer();
      const session=connect(origin);
      const timeout=setTimeout(()=>session.destroy(Error('APNs timeout')),12000);
      session.once('error',reject);
      session.once('close',()=>{clearTimeout(timeout);reject(Error('APNs closed'))});
      const request=session.request({':method':'POST',':path':'/3/device/'+token,authorization,
        'apns-topic':topic,'apns-push-type':'alert','apns-priority':'10','apns-expiration':'0'});
      request.once('error',error=>{reject(error);session.destroy()});
      request.once('response',headers=>{
        resolve(Number(headers[':status']));
        session.close();
      });
      request.resume();
      request.end(JSON.stringify({aps:{alert:{title:'DotChat',body:'Dot 有一条新回复'},sound:'default'},chatId:'dots'}));
    });
  }};
}

export function registerPush(app:FastifyInstance,auth:Auth,provider?:Provider) {
  app.post('/dots/push',{bodyLimit:2048},async(req,reply)=>{
    const data=z.union([z.strictObject({enabled:z.literal(false)}),z.strictObject({
      enabled:z.literal(true),token:z.string().regex(/^(?:[a-f0-9]{2}){16,256}$/),topic:z.string().max(255)
    })]).parse(req.body);
    if(!data.enabled){
      auth.pushToken(req.headers.authorization);
      return {ok:true};
    }
    if(!provider)return reply.code(409).send({message:'服务器尚未配置 APNs，请先配置推送密钥和应用标识。'});
    if(provider.topic!==data.topic)return reply.code(409).send({message:'签名应用标识与服务器 APNs 配置不一致。'});
    if(!auth.pushToken(req.headers.authorization,{...data,environment:provider.environment}))
      return reply.code(401).send({message:'请重新配对设备'});
    return {ok:true};
  });
  return ()=>{
    if(!provider)return;
    for(const {device,token} of auth.subscribers(provider.topic,provider.environment)){
      void provider.send(token).then(status=>{
        if(status===410)auth.expirePush(device,token);
        else if(status!==200)console.warn('APNs 未接受通知',status);
      }).catch(()=>console.warn('APNs 推送未完成'));
    }
  };
}
