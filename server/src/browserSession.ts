import { randomUUID, createHash } from 'node:crypto';
import { constants, accessSync, existsSync, lstatSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from 'node:fs';
import { join, isAbsolute } from 'node:path';
import { chromium, type Browser, type BrowserContext, type Page } from 'playwright-core';
import { allowedHosts, browserError, checkedURL, compact, costsMoneyOrChangesAccount, gate, safePageURL } from './browserRules.js';
import { browserTunnel } from './browserNetwork.js';

type Storage = Awaited<ReturnType<BrowserContext['storageState']>>;
export type SiteAccount = {id: string; host: string; saved: number; previews: boolean};
export type SiteConfig = {hosts: Set<string>; resources: Set<string>; executable?: string; issue?:string};
export function siteConfig(env = process.env): SiteConfig {
  try {
    return {
      hosts: allowedHosts(env.DOTCHAT_BROWSER_HOSTS),
      resources: allowedHosts(env.DOTCHAT_BROWSER_RESOURCES),
      executable: env.DOTCHAT_BROWSER_BIN?.trim() || undefined
    };
  } catch {
    // Disable all browser destinations rather than losing chat availability.
    return {hosts:new Set(),resources:new Set(),issue:'请检查服务器浏览器域名，填写完整域名并用英文逗号分隔。'};
  }
}
export function browserInstalled(config: SiteConfig) {
  try {
    const file = config.executable ?? chromium.executablePath();
    if(!isAbsolute(file) || !statSync(file).isFile())return false;
    accessSync(file, constants.X_OK);
    return true;
  } catch { return false; }
}

// One independently revocable login per exact destination. No import of the
// system browser's profile. Replacing a login invalidates saved task bindings.
export class SiteAccounts {
  private readonly directory: string;
  constructor(dir: string) {
    this.directory = join(dir, 'dots', 'browser');
  }
  private path(host: string) {
    return join(this.directory, createHash('sha256').update(host).digest('hex') + '.json');
  }
  private read(host: string): (SiteAccount & {state: Storage}) | undefined {
    const path = this.path(host);
    if (!existsSync(path)) return;
    try {
      const info = lstatSync(path);
      if (!info.isFile() || info.nlink!==1 || info.size>4*1024*1024 || realpathSync(path)!==path) {
        browserError('网站会话文件不可用。',409);
      }
      const file = JSON.parse(readFileSync(path,'utf8')) as SiteAccount & {state:Storage};
      if (file.host === host && typeof file.id==='string' && file.id && file.state &&
          typeof file.previews==='boolean' && Number.isSafeInteger(file.saved)) return file;
    } catch { /* Do not forward file contents or local paths. */ }
    browserError('无法读取此网站的登录状态，请重新登录。',409);
  }
  info(host: string): SiteAccount | undefined {
    const account = this.read(host);
    if (account) return {id:account.id,host,saved:account.saved,previews:account.previews};
  }
  require(host: string, id: string) {
    const account = this.read(host);
    if (account?.id !== id) browserError('网站账号已断开或更换，请重新登录并在任务里确认账号。',409);
    return account;
  }
  remove(host: string, id: string) {
    this.require(host,id);
    rmSync(this.path(host));
  }
  async save(host: string, context: BrowserContext, current?: string, previews = false, check?:()=>boolean) {
    const state = await context.storageState({indexedDB:true});
    if (check && !check()) browserError('登录窗口已关闭或账号已变更，本次未保存。',409);
    state.origins = state.origins.filter(entry=>entry.origin === 'https://' + host);
    state.cookies = state.cookies.filter(cookie=>cookie.domain === host ||
      (cookie.domain.startsWith('.') && (cookie.domain.slice(1) === host || host.endsWith(cookie.domain))));
    if (!state.cookies.length && !state.origins.length) browserError('未检测到可保存的会话，请完成网站登录。',409);
    const old = current ? this.require(host,current) : undefined;
    // Renewing cookies must not change the login the user confirmed, or their
    // choice of whether to retain private page previews.
    const data = JSON.stringify({host,id:old?.id ?? randomUUID(),saved:old?.saved ?? Date.now(),
      previews:old?.previews ?? previews,state});
    if (Buffer.byteLength(data) > 4 * 1024 * 1024) browserError('此网站保存的会话过大。',409);
    mkdirSync(this.directory,{recursive:true,mode:0o700});
    if (realpathSync(this.directory)!==this.directory)browserError('网站会话目录无效。',409);
    const path = this.path(host), tmp = path + '.' + randomUUID() + '.tmp';
    try {
      writeFileSync(tmp, data, {mode:0o600,flag:'wx'});
      renameSync(tmp,path);
    } finally { rmSync(tmp,{force:true}); }
  }
}

function browserEnvironment() {
  // No Codex/provider credentials or device bearer are inherited by Chromium.
  const safe: Record<string,string> = {};
  for (const name of ['PATH','HOME','LANG','LC_ALL','XDG_RUNTIME_DIR','XDG_CONFIG_HOME','XDG_CACHE_HOME',
    'DISPLAY','WAYLAND_DISPLAY','XAUTHORITY','TMPDIR','TEMP','TMP','SYSTEMROOT','USERPROFILE']) {
    const value = process.env[name];
    if (value) safe[name] = value;
  }
  return safe;
}

const viewport = {width:390,height:700};
export class SiteSession {
  private browser?: Browser;
  private tunnel?: Awaited<ReturnType<typeof browserTunnel>>;
  private closed = false;
  private canSubmit = false;
  private rejectedLogin = false;
  private blockedOperation = false;
  page!: Page;
  context!: BrowserContext;
  constructor(readonly config: SiteConfig, readonly host: string, readonly login = false) {}
  async start(url: string, state?: Storage, headed = false) {
    if (checkedURL(url,this.config.hosts).hostname !== this.host) browserError('目标站点不匹配。');
    if (!browserInstalled(this.config)) browserError('服务器尚未安装浏览器，请按部署指南安装 Chromium。',409);
    const destinations = new Set([this.host, ...this.config.resources]);
    this.tunnel = await browserTunnel(destinations);
    if (this.closed) { this.tunnel.close(); throw Error('已停止'); }
    this.browser = await chromium.launch({
      channel: this.config.executable ? undefined : 'chromium',
      executablePath: this.config.executable, headless:!headed, chromiumSandbox:true,
      // The first sandboxed launch on a cold Linux host can take longer than
      // a navigation. Keep the independent per-page and whole-run limits.
      env:browserEnvironment(), proxy:this.tunnel.proxy, timeout:30_000,
      args:['--disable-quic','--disable-background-networking','--force-webrtc-ip-handling-policy=disable_non_proxied_udp'],
      handleSIGINT:false, handleSIGHUP:false, handleSIGTERM:false
    });
    if (this.closed) { await this.browser.close(); throw Error('已停止'); }
    this.context = await this.browser.newContext({
      locale:'zh-CN',viewport, isMobile:true,hasTouch:true,deviceScaleFactor:1.5,
      storageState:state,serviceWorkers:'block',acceptDownloads:false,
      permissions:[],ignoreHTTPSErrors:false
    });
    this.context.setDefaultTimeout(4500);
    this.context.setDefaultNavigationTimeout(12_000);
    this.context.on('response',response=>{
      const request = response.request();
      if (!this.login && response.status() === 401 && safePageURL(response.url())?.hostname === this.host &&
          ['document','xhr','fetch'].includes(request.resourceType())) this.rejectedLogin = true;
    });
    await this.context.route('**/*',async route=>{
      const req = route.request(), target = safePageURL(req.url());
      const same = target?.hostname === this.host;
      const read = ['GET','HEAD','OPTIONS'].includes(req.method());
      const resource = !req.isNavigationRequest() && ['script','image','stylesheet','font'].includes(req.resourceType());
      const sensitive = !this.login && !!target && !resource &&
        costsMoneyOrChangesAccount(decodeURIComponent(target.pathname) + ' ' + target.searchParams.toString());
      if (sensitive && (req.isNavigationRequest() || !read)) this.blockedOperation = true;
      const allowed = !this.closed && target && !sensitive && (same || (resource && this.config.resources.has(target.hostname))) &&
        (read || (same && (this.login || this.canSubmit) && req.method() === 'POST')) &&
        !['media','eventsource','websocket'].includes(req.resourceType());
      if (allowed && !read && !this.login) this.canSubmit = false;
      await (allowed ? route.continue() : route.abort('blockedbyclient')).catch(()=>{});
    });
    await this.context.routeWebSocket('**/*',socket=>socket.close().catch(()=>{}));
    this.page = await this.context.newPage();
    this.context.on('page',other=>{ if (other !== this.page) void other.close().catch(()=>{}); });
    this.page.on('dialog', dialog=>void dialog.dismiss().catch(()=>{}));
    this.page.on('filechooser', chooser=>void chooser.setFiles([]).catch(()=>{}));
    this.page.on('download', file=>void file.cancel().catch(()=>{}));
    await this.navigate(url);
  }
  ensureSite() {
    if (this.closed || safePageURL(this.page.url())?.hostname !== this.host) {
      browserError('网页跳转离开了授权网站，操作已停止。',409);
    }
  }
  async navigate(url: string) {
    if (safePageURL(url)?.hostname !== this.host) browserError('只允许打开本站链接。',403);
    const response = await this.page.goto(url,{waitUntil:'domcontentloaded'});
    this.ensureSite();
    if (response && response.status() >= 400) {
      if (response.status() === 401 && !this.login) { this.rejectedLogin = true; return; }
      browserError('网站拒绝访问或暂时不可用，请到网站检查。',409);
    }
    await this.settle();
  }
  async settle() {
    await this.page.waitForLoadState('load',{timeout:2200}).catch(()=>{});
    // Give client-rendered pages a chance to replace placeholders.
    await this.page.locator('body').waitFor({state:'visible',timeout:3500}).catch(()=>{});
    await this.page.waitForTimeout(450);
    this.ensureSite();
  }
  async read() {
    this.ensureSite();
    const text = await this.page.locator('body').evaluate(body=>
      (body instanceof HTMLElement ? body.innerText : body.textContent ?? '').slice(0,160_000),undefined,{timeout:3500});
    const password = await this.page.locator('input[type=password]:visible, input[autocomplete=one-time-code]:visible').count() > 0;
    this.ensureSite();
    const url = this.page.url();
    const title = compact(await this.page.title(),100) || this.host;
    this.ensureSite();
    if(url!==this.page.url()) browserError('页面正在跳转，请稍后重新打开。',409);
    return {url,title,text,gate:this.rejectedLogin ? 'login' as const : gate(text,url,password)};
  }
  get blocked() { return this.blockedOperation; }
  async links() {
    this.ensureSite();
    const items=await this.page.locator('a[href]:visible').evaluateAll(nodes=>nodes.slice(0,60).map(node=>({
      title:(node instanceof HTMLElement ? node.innerText : '').trim().slice(0,80),
      url:node instanceof HTMLAnchorElement ? node.href.slice(0,2049) : ''
    })));
    const links=new Map<string,string>();
    for(const item of items) {
      const url=safePageURL(item.url);
      const title=compact(item.title,48);
      if(!url || !title || url.hostname!==this.host || url.search || url.hash || url.href===this.page.url() ||
        url.href.length>512 || costsMoneyOrChangesAccount(title+' '+decodeURIComponent(url.pathname)))continue;
      try { checkedURL(url.href,this.config.hosts); } catch {continue;}
      links.set(url.href,title);
      if(links.size>=8)break;
    }
    return [...links].map(([url,title])=>({title,url}));
  }
  allowRewardPost() {
    this.ensureSite();
    if (this.rejectedLogin || this.blockedOperation) browserError('请检查站点登录和操作权限。',409);
    this.canSubmit = true;
  }
  async screenshot() {
    this.ensureSite();
    const bytes = await this.page.screenshot({
      type:'jpeg', quality:74, timeout:3500, scale:'device',animations:'disabled',caret:'hide',
      mask:[this.page.locator(this.login ? 'input[type=password],input[autocomplete=one-time-code]' :
        'input,textarea,[contenteditable=true],iframe,[autocomplete=one-time-code]')]
    });
    this.ensureSite();
    if (bytes.length > 512 * 1024) browserError('网页预览太大。',409);
    return bytes;
  }
  async close() {
    this.closed = true;
    this.tunnel?.close();
    await this.browser?.close().catch(()=>{});
  }
}
