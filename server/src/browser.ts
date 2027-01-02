import { randomUUID } from 'node:crypto';
import type { FastifyInstance } from 'fastify';
import { z } from 'zod';
import type { Database } from './database.js';
import { BrowserHistory, type BrowserVisit } from './browserHistory.js';
import {
  browserError, buttons, checkedURL, compact, costsMoneyOrChangesAccount, isReward,
  rewardVisible, validatePlan, type BrowserIntent, type BrowserPlan
} from './browserRules.js';
import { browserInstalled, SiteAccounts, siteConfig, SiteSession } from './browserSession.js';

type PageState = Awaited<ReturnType<SiteSession['read']>>;
type Login = {
  session:SiteSession; id:string; owner:string; timer:NodeJS.Timeout; pending:boolean; expires:number;
  replace?:string; frame?:{id:string;url:string;created:number};
};
export type BrowserResult = {text:string; status:string; quiet?:boolean; pause?:boolean; failed?:boolean; publicText?:string};
type RunOptions = {
  signal:AbortSignal; timezone:string; messageId:string; taskId?:string;
  onVisit:(visit:BrowserVisit)=>void;
};
const authPath = '/dots/browser';
const loginStep = z.discriminatedUnion('action',[
  z.strictObject({action:z.literal('refresh'),id:z.uuid()}),
  z.strictObject({action:z.literal('tap'),id:z.uuid(),frame:z.uuid(),x:z.number().min(0).max(1),y:z.number().min(0).max(1)}),
  z.strictObject({action:z.literal('scroll'),id:z.uuid(),frame:z.uuid(),down:z.boolean()}),
  z.strictObject({action:z.literal('save'),id:z.uuid(),frame:z.uuid(),previews:z.boolean()}),
  z.strictObject({action:z.literal('cancel'),id:z.uuid()})
]);
const cancelled = ()=>Object.assign(Error('已停止浏览'),{name:'AbortError'});
const errorText = (e:unknown) => e instanceof Error && 'statusCode' in e ? e.message : '网页暂时无法打开，请检查网站、网络、浏览器安装和站点授权。';
function challenge(result:PageState): BrowserResult | undefined {
  if (result.gate === 'verify') return {status:'需要人工验证', text:'网站要求人工验证，我已停止操作。请在「浏览器」里手动完成验证。',pause:true};
  if (result.gate === 'login') return {status:'需要登录',text:'网站要求登录，请在「浏览器」里登录并重新确认任务账号。',pause:true};
}

export class DotBrowser {
  readonly history:BrowserHistory;
  readonly accounts:SiteAccounts;
  private login?:Login;
  private active?:SiteSession;
  private closed = false;
  constructor(dir:string, db:Database, readonly config=siteConfig()) {
    this.history = new BrowserHistory(db);
    this.accounts = new SiteAccounts(dir);
  }

  get busy() { return !!this.login || !!this.active; }
  instructions() {
    const available = this.config.hosts.size && browserInstalled(this.config);
    return [
      'DotChat 的浏览器由服务器单独控制。只在当前用户明确发出命令时执行，不能通过命令行、脚本或读取登录文件替代。不要向用户索要密码、验证码或 Cookie。',
      available ? '支持对已授权 HTTPS 网站打开网页、打开站内链接、总结公开网页、监测变化、签到和领取免费福利。' :
        '浏览器尚未启用，需要管理员安装 Chromium 并在服务器设置 DOTCHAT_BROWSER_HOSTS。',
      '用户可在右上角「浏览器」查看访问记录、登录网站。示例句式：“打开 https://example.org/”“每天早上九点去 https://example.org/daily 签到”。需要账号的操作必须通过应用确认。当前轮没有真实浏览结果就不要宣称已经执行。'
    ].join('\n');
  }
  validate(plan:BrowserPlan) {
    if(this.config.issue)browserError(this.config.issue,409);
    if (!this.config.hosts.size) browserError('服务器尚未启用浏览器，请先配置允许访问的网站。',409);
    const result = validatePlan(plan,this.config.hosts);
    if (result.accountId) this.accounts.require(new URL(result.url).hostname,result.accountId);
    if (!browserInstalled(this.config)) browserError('请先在服务器安装 Chromium，再使用浏览器任务。',409);
    return result;
  }
  fromIntent({plan,signedIn}:BrowserIntent) {
    if(this.config.issue)browserError(this.config.issue,409);
    const host = checkedURL(plan.url,this.config.hosts).hostname;
    const accountId = signedIn ? this.accounts.info(host)?.id : undefined;
    if (signedIn && !accountId) browserError('请先在右上角「浏览器 → 网站账号」登录 ' + host + '，再发送这条消息。',409);
    return this.validate({...plan,accountId});
  }
  async run(input:BrowserPlan, options:RunOptions):Promise<BrowserResult> {
    const {signal,messageId,taskId,timezone,onVisit} = options;
    if (this.closed || signal.aborted) throw cancelled();
    if (this.busy) return {text:'浏览器正在使用中，请稍后再试。',status:'浏览器忙',failed:true};
    let plan:BrowserPlan;
    try { plan = this.validate(input); }
    catch(e) { return {status:'请检查网站授权',text:errorText(e),pause:true}; }
    const host = new URL(plan.url).hostname;
    const account = plan.accountId ? this.accounts.require(host,plan.accountId) : undefined;
    const session = new SiteSession(this.config,host);
    this.active = session;
    const stop = ()=>{ void session.close(); };
    const timer = setTimeout(stop,45_000);
    signal.addEventListener('abort',stop,{once:true});
    let clicked = false;
    const capture = async (state:PageState,status:string)=>{
      if (signal.aborted) throw cancelled();
      let hidden = !!state.gate || !!account && !account.previews;
      const jpeg = !hidden ? await session.screenshot().catch(()=>undefined) : undefined;
      const links = !hidden && !account ? await session.links().catch(()=>[]) : undefined;
      const current = !hidden ? await session.read().catch(()=>undefined) : undefined;
      if (!current || current.url !== state.url || current.gate) hidden = true;
      if (signal.aborted) throw cancelled();
      const visit = this.history.record(messageId,{
        url:hidden ? 'https://' + host : state.url, title:hidden ? host : state.title,
        excerpt:state.gate ? '登录和验证页面不保存画面。' :
          hidden ? '此页面未保存预览。' : compact(state.text,260),
        status,source:'browser',links:hidden ? undefined : links
      },hidden ? undefined : jpeg);
      if (visit) onVisit(visit);
    };
    try {
      await session.start(plan.url,account?.state);
      let state = await session.read();
      let outcome = challenge(state);
      const routeLabel = plan.action === 'click' ? plan.label : plan.via;
      if (!outcome && routeLabel) {
        await capture(state,'已打开');
        const link = session.page.getByRole('link',{name:routeLabel,exact:true}).filter({visible:true});
        await link.first().waitFor({state:'visible',timeout:3000}).catch(()=>{});
        if (await link.count() !== 1) {
          return {text:'没有找到唯一匹配的站内链接，请检查链接文字。',status:'链接不明确',failed:true};
        }
        const href = await link.evaluate(node=>node instanceof HTMLAnchorElement ? node.href : '');
        const target = href && URL.canParse(href,state.url) ? new URL(href,state.url) : undefined;
        if (!target || target.hostname !== host || costsMoneyOrChangesAccount(decodeURIComponent(target.pathname))) {
          return {text:'已打开原网页，目标链接超出了这次授权。',status:'链接未打开',failed:true};
        }
        await session.navigate(checkedURL(target.href,this.config.hosts).href);
        state = await session.read();
        outcome = challenge(state);
      }
      if (!outcome && plan.action === 'summarize' && !account) {
        outcome = state.text.trim() ? {status:'已打开',text:'已打开网页。',publicText:state.text.slice(0,16_000)}
          : {status:'没有读到正文',text:'没有读到可供总结的公开正文，请打开预览查看。',failed:true};
      }
      if (!outcome && plan.action === 'watch') {
        const observed = plan.label ? state.text.split('\n').filter(line=>line.includes(plan.label!)).join('\n') : state.text;
        if (!state.text.trim()) outcome={text:'这次没有读到网页正文，保留上次的对比记录。',status:'没有读到正文',failed:true};
        else {
          const comparison = this.history.observe(plan,observed,taskId);
          const status = comparison === 'first' ? '首次记录' : comparison === 'changed' ? '网页有变化' : '暂无变化';
          const detail = plan.label ? (observed ? '找到了关注的文字。' : '目前没有找到关注的文字。') : '';
          outcome = {status,text: (comparison === 'first' ? '已保存首次检查结果，下次会和这次对比。' :
            comparison === 'changed' ? '网页内容有变化，可以打开预览查看。' : '网页内容与上次相同。') + detail,
            quiet:comparison === 'same' && !!taskId};
        }
      }
      if (!outcome && isReward(plan.action)) {
        const verb = plan.action === 'checkin' ? '签到' : '领取';
        const labels = plan.label ? [plan.label] : plan.action === 'checkin' ? buttons.checkin : buttons.claim;
        const pattern = new RegExp('^(?:' + labels.map(s=>s.replace(/[.*+?^$()|[\]\\]/g,'\\$&')).join('|') + ')$','i');
        const button = session.page.getByRole('button',{name:pattern}).or(session.page.getByRole('link',{name:pattern})).filter({visible:true});
        if (!rewardVisible(plan,state.text)) {
          await button.first().waitFor({state:'visible',timeout:3200}).catch(()=>{});
          state = await session.read();
        }
        outcome = challenge(state);
        if (!outcome && rewardVisible(plan,state.text)) outcome = {status:'已完成，无需重复',text:'网页显示已' + verb + '，这次没有重复操作。'};
        if (!outcome && (await button.count() !== 1 || !await button.isEnabled())) {
          outcome = {status:'请检查按钮',text:'没有找到唯一可用的' + verb + '按钮，未点击。请核对网页和按钮文字。',failed:true};
        }
        if (!outcome) {
          const examine = ()=>button.evaluate(node=>{
            const group = node.closest('form,li,article,[role="dialog"]') ?? node.parentElement;
            return [(group as HTMLElement | null)?.innerText?.slice(0,3000),node.getAttribute('href'),
              node.getAttribute('formaction'),node.getAttribute('title'),node.closest('form')?.getAttribute('action')].join(' ');
          });
          const nearby = await examine();
          if (costsMoneyOrChangesAccount(nearby)) {
            outcome = {status:'需要手动确认',text:'按钮附近有付款、授权或账号操作提示，已停止，请手动核对。',pause:true};
          } else {
            const before = state.url;
            await capture(state,'点击前');
            // Re-check the login and exact target after the asynchronous capture.
            state = await session.read();
            outcome = challenge(state);
            if (!outcome && (signal.aborted || state.url !== before || await button.count() !== 1 ||
                !await button.isEnabled() || await examine() !== nearby || session.blocked ||
                rewardVisible(plan,state.text))) outcome={status:'页面已变化',text:'页面已变化，没有点击，请核对网页。',failed:true};
            if (!outcome && plan.accountId) this.accounts.require(host,plan.accountId);
            if (!outcome && !this.history.reserve(plan,timezone)) {
              outcome = {status:'已避免重复点击',text:'今天已在这个网站尝试过' + verb + '，未重复点击。请查看上次记录。'};
            }
            if (!outcome) {
              if (signal.aborted) throw cancelled();
              session.allowRewardPost();
              clicked = true;
              await button.click({timeout:4000});
              for (let attempt=0;attempt<10;attempt++) {
                await session.page.waitForTimeout(attempt === 0 ? 180 : 460);
                state = await session.read();
                outcome = challenge(state);
                if (outcome) break;
                if (session.blocked) {
                  outcome = {status:'需要手动确认',text:'已停止后续操作，请手动确认网页上的结果。',pause:true};
                  break;
                }
                if (rewardVisible(plan,state.text)) {
                  outcome = {status:verb+'成功',text:'网页确认' + verb + '成功。'};
                  break;
                }
              }
              outcome ??= {status:'结果待核实',text:'已点击一次，但没有看到成功提示。请打开网页核对，今天不会重复点击。',failed:true};
            }
          }
        }
      }
      outcome ??= {status:'已打开',text:'已打开 ' + host + '，可以在下方查看网页。'};
      await capture(state,outcome.status);
      if (account && !state.gate && !signal.aborted) {
        await this.accounts.save(host,session.context,account.id).catch(()=>{
          outcome!.text += ' 网站会话未能续存，下次可能需要重新登录。';
        });
      }
      if (signal.aborted) throw cancelled();
      return outcome;
    } catch(e) {
      if (signal.aborted) throw cancelled();
      return {status:clicked ? '结果待核实' : '浏览未完成',failed:true,
        text:clicked ? '已尝试点击，未能核实结果。今天不会重复点击，请到网站检查。' : errorText(e)};
    } finally {
      clearTimeout(timer);
      signal.removeEventListener('abort',stop);
      await session.close();
      this.active = undefined;
    }
  }
  private async finishLogin(login:Login) {
    clearTimeout(login.timer);
    await login.session.close();
    if (this.login === login) this.login = undefined;
  }
  async close() {
    this.closed = true;
    if (this.login) await this.finishLogin(this.login);
    await this.active?.close();
  }
  private async loginFrame(login:Login) {
    for(let attempt=0;attempt<2;attempt++) {
      const url=login.session.page.url();
      const bytes = await login.session.screenshot();
      if (url!==login.session.page.url())continue;
      if (this.login!==login || login.expires<=Date.now())browserError('登录窗口已失效，请重新打开。',410);
      login.frame={id:randomUUID(),url,created:Date.now()};
      return {id:login.id,frame:login.frame.id,host:login.session.host,expires:login.expires,image:bytes.toString('base64')};
    }
    browserError('网站正在跳转，请刷新画面。',409);
  }
  routes(app:FastifyInstance, clearHistory:()=>void, pauseAccount:(id:string)=>void) {
    app.get(authPath,async()=>({
      installed:browserInstalled(this.config),hosts:[...this.config.hosts],issue:this.config.issue,
      accounts:[...this.config.hosts].flatMap(host=>this.accounts.info(host) ?? [])
    }));
    app.get(authPath+'/history',async req=>{
      const query = z.strictObject({messageId:z.uuid().optional(),before:z.uuid().optional()}).parse(req.query);
      return this.history.list(query.messageId,query.before);
    });
    app.get(authPath+'/preview',async (req,reply)=>{
      const {id} = z.strictObject({id:z.uuid()}).parse(req.query);
      const jpeg = this.history.preview(id) ?? browserError('此预览已过期或已移除。',404);
      return reply.type('image/jpeg').header('X-Content-Type-Options','nosniff').header('Cache-Control','private, no-store').send(jpeg);
    });
    app.post(authPath+'/clear',async req=>{
      z.strictObject({confirm:z.literal(true)}).parse(req.body);
      clearHistory();
      return {ok:true};
    });
    app.post(authPath+'/disconnect',async req=>{
      const {id,host} = z.strictObject({host:z.string().max(253),id:z.uuid()}).parse(req.body);
      if (this.busy) browserError('请先结束当前浏览器操作。',409);
      if (!this.config.hosts.has(host)) browserError('网站未授权。',403);
      this.accounts.require(host,id);
      pauseAccount(id);
      this.accounts.remove(host,id);
      return {ok:true};
    });
    app.post(authPath+'/login',{bodyLimit:4096},async req=>{
      const {url,replace} = z.strictObject({url:z.string(),replace:z.uuid().optional()}).parse(req.body);
      const host = checkedURL(url,this.config.hosts).hostname;
      if (this.busy || this.closed) browserError('浏览器正在使用中，请稍后再试。',409);
      if (this.accounts.info(host)?.id !== replace) browserError('已保存的网站账号发生了变化，请刷新后再试。',409);
      const session = new SiteSession(this.config,host,true);
      const login:Login = {id:randomUUID(),owner:req.headers.authorization!,session,replace,expires:Date.now()+300_000,
        pending:true,timer:setTimeout(()=>void this.finishLogin(login),300_000)};
      this.login = login;
      try {
        await session.start(url);
        return await this.loginFrame(login);
      } catch(e) {
        await this.finishLogin(login);
        browserError(errorText(e),409);
      } finally { login.pending = false; }
    });
    app.post(authPath+'/login/step',{bodyLimit:1024},async req=>{
      const step = loginStep.parse(req.body);
      const login = this.login;
      if (!login || login.id !== step.id || login.owner !== req.headers.authorization || login.expires <= Date.now()) {
        browserError('登录窗口已失效，请重新打开。',410);
      }
      if (step.action === 'cancel') { login.expires=0; await this.finishLogin(login); return {ok:true}; }
      if (login.pending) browserError('上一项操作尚未完成。',409);
      login.pending = true;
      const {session} = login;
      try {
        session.ensureSite();
        if (step.action !== 'refresh') {
          const frame=login.frame;
          if (!frame || frame.id!==step.frame || frame.url!==session.page.url() || Date.now()-frame.created>60_000) {
            browserError('登录画面已变化或过期，请先刷新画面。',409);
          }
          // Only a single action may be sent from each displayed screenshot.
          login.frame=undefined;
        }
        if (step.action === 'save') {
          const state = await session.read();
          if (state.gate) browserError('请先在网站完成登录并返回已登录的页面。',409);
          await this.accounts.save(session.host,session.context,undefined,step.previews,()=>!this.closed &&
            this.login===login && Date.now()<login.expires && state.url===session.page.url() &&
            this.accounts.info(session.host)?.id===login.replace);
          try { if(login.replace)pauseAccount(login.replace); }
          finally { await this.finishLogin(login); }
          return {ok:true};
        }
        if (step.action === 'tap') await session.page.mouse.click(step.x*389,step.y*699);
        if (step.action === 'scroll') await session.page.mouse.wheel(0,step.down ? 450 : -450);
        if (step.action !== 'refresh') await session.settle();
        return await this.loginFrame(login);
      } catch(e) {
        browserError(errorText(e),409);
      } finally { login.pending = false; }
    });
  }
}
