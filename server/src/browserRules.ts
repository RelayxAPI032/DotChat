import { isIP } from 'node:net';
import { z } from 'zod';

export function browserError(message: string, statusCode = 400): never {
  throw Object.assign(new Error(message), { statusCode });
}

const label = z.string().trim().min(1).max(48).regex(/^[^\p{C}<>]+$/u);
export const planSchema = z.strictObject({
  action: z.enum(['open', 'click', 'checkin', 'claim', 'watch', 'summarize']),
  url: z.string().trim().max(2048),
  via: label.optional(),
  label: label.optional(),
  success: label.optional(),
  accountId: z.uuid().optional()
});
export type BrowserPlan = z.infer<typeof planSchema>;
export type BrowserAction = BrowserPlan['action'];
export const actionNames: Record<BrowserAction,string> = {
  open: '打开网页', click: '打开链接', checkin: '签到', claim: '领取免费福利', watch: '监测网页变化',
  summarize:'用 Codex 总结公开网页'
};
export const isReward = (action: BrowserAction) => action === 'checkin' || action === 'claim';

export function isWebHost(host: string) {
  return host.length <= 253 && !isIP(host) &&
    /^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{1,62}$/i.test(host) &&
    !/\.(?:localhost|local|internal|lan|home|arpa|onion)$/i.test(host);
}

export function allowedHosts(raw = '') {
  const hosts = new Set<string>();
  for (const entry of raw.split(',')) {
    const host = entry.trim().toLowerCase();
    if (!host) continue;
    if (!isWebHost(host)) throw Error('浏览器站点请填写完整域名，用逗号分隔，不要包含路径、端口或通配符。');
    hosts.add(host);
  }
  if (hosts.size > 64) throw Error('浏览器站点列表过长。');
  return hosts;
}

// A receipt or a visit must never double as a reusable signed link.
export function safePageURL(raw: string): URL | undefined {
  if (!/^https:\/\//i.test(raw) || raw.length > 2048 || /[\s\\\p{C}]/u.test(raw)) return;
  try {
    const url = new URL(raw);
    if (url.protocol !== 'https:' || url.username || url.password || url.port || !isWebHost(url.hostname) ||
        url.href.length > 2048 || /^https:\/\/[^/?#]*@/i.test(raw)) return;
    if (/[\p{C}\\]/u.test(decodeURIComponent(url.pathname))) return;
    return url;
  } catch { return; }
}

export function displayURL(raw: string): string | undefined {
  const url = safePageURL(raw);
  if (!url) return;
  const path = decodeURIComponent(url.pathname);
  if (/(?:^|\/)(?:oauth2?|callback|authorize|reset-password|magic-link|token|sso)(?:\/|$)|[a-zA-Z0-9_-]{40,}/i.test(path)) {
    return url.origin + '/';
  }
  return url.origin + url.pathname;
}

export function privateAddress(raw:string) {
  const url = safePageURL(raw);
  if (!url) return false;
  return displayURL(raw) !== url.origin + url.pathname ||
    Array.from(url.searchParams).some(([key,value])=>/token|auth|session|pass|secret|signature|ticket|code|key|^sig$|^sid$/i.test(key) || value.length > 160) ||
    !!url.hash && !/^#\/[a-zA-Z0-9._~/-]*$/.test(url.hash);
}

export function hasPrivateLink(text:string) {
  for(const match of text.matchAll(/https?:\/\/[^\s，。！？、；「」“”<>"']+/gi)) {
    const link = match[0];
    if (/^https?:\/\/[^/?#]*@/i.test(link) || privateAddress(link)) return true;
  }
  return false;
}

export function checkedURL(raw: string, hosts: ReadonlySet<string>) {
  const url = safePageURL(raw);
  if (!url || privateAddress(raw)) {
    browserError('请使用公开的 HTTPS 网页地址，不要包含账号、端口、登录凭证或一次性链接。');
  }
  if (!hosts.has(url.hostname)) browserError('此网站未获授权。请先在服务器的浏览器站点列表中添加完整域名。', 403);
  return url;
}

export const buttons = {
  checkin: ['签到', '每日签到', '立即签到', '今日签到', '点击签到', '一键签到', '签到领积分', '签到领奖', 'Check in', 'Daily check-in'],
  claim: ['免费领取', '立即领取', '领取福利', '领取奖励', '领取今日奖励', '领取每日奖励', '领取今日福利', '领取积分', '领取', 'Claim', 'Claim reward', 'Claim daily reward']
};
const dangerous = /充值|付款|支付|购买|下单|订阅|续费|扣除|扣费|付费|兑换|消耗|绑定|开通|授权|转账|删除|注销|退出|分享|邀请|抽奖|提现|转赠|打赏|捐赠|[¥￥$€£]|\b(?:pay(?:ment)?|checkout|order|subscribe|buy|transfer|delete|logout|withdraw|redeem|charge)\b/i;
export function validatePlan(input: BrowserPlan, hosts: ReadonlySet<string>): BrowserPlan {
  const plan = planSchema.parse(input);
  plan.url = checkedURL(plan.url, hosts).href;
  if (plan.action === 'summarize' && plan.accountId) browserError('网页摘要只支持无需登录的公开网页。');
  if (plan.label && ['open','summarize'].includes(plan.action)) browserError('打开或总结网页无需按钮文字。');
  if (plan.action === 'click' && !plan.label) browserError('请填写要打开的站内链接文字。');
  if (plan.via && (plan.action === 'click' || plan.action === 'open' || dangerous.test(plan.via))) {
    browserError('请为签到、领取、总结或监测选择一个普通站内链接。');
  }
  if (plan.success && !isReward(plan.action)) browserError('只有签到和领取需要成功提示。');
  if (plan.label && plan.action !== 'watch' && dangerous.test(plan.label)) browserError('请仅选择免费签到、领取或普通站内链接。');
  if (isReward(plan.action)) {
    if (!plan.accountId) browserError('请先在「浏览器 → 网站账号」登录，确认使用这个账号后再试。', 409);
    if (plan.label && !(plan.action === 'checkin' ? /签到|check[ -]?in/i : /领取|领福利|领积分|领奖|claim/i).test(plan.label)) {
      browserError('按钮文字需明确表示签到或领取。');
    }
    if (plan.success && (plan.success.length < 3 || plan.label === plan.success || /失败|未领取|未签到|出错|重试|error|failed/i.test(plan.success))) {
      browserError('请填写明确的成功提示，与按钮文字区分。');
    }
  }
  return plan;
}

export function planDescription(plan: BrowserPlan) {
  return [actionNames[plan.action], plan.url,
    plan.via ? '先打开站内链接「' + plan.via + '」' : '',
    plan.label ? (plan.action === 'watch' ? '关注' : '目标') + '「' + plan.label + '」' : '',
    plan.success ? '成功提示「' + plan.success + '」' : '',
    plan.accountId ? '使用该网站已保存的账号' : '不使用登录状态'
  ].filter(Boolean).join(' · ');
}

export type BrowserIntent = {plan: BrowserPlan; signedIn: boolean};

// Only the current, affirmative user command can select a browser action.
// Never infer an action from a model answer, an attachment or old chat text.
export function browserIntent(text: string): BrowserIntent | undefined {
  const line = text.trim().replace(/[。！!]+$/u,'');
  if (line.length > 2400 || /[\r\n]/.test(line)) return;
  const links = [...line.matchAll(/https?:\/\/[^\s，。！？、；「」“”<>"']+/gi)];
  if (links.length !== 1) return;
  // Chinese paths may literally contain "签到". A compact "去…签到"
  // command is recognized only after an ASCII URL and an explicit preposition.
  const prefix = line.slice(0,links[0].index).trim();
  const url = /(?:去|在|到)$/.test(prefix) ?
    links[0][0].replace(/(?<=[\w.-])(?:帮我|去)?(?:自动)?(?:签到|打卡|领福利|领取(?:免费)?福利)$/u,'') : links[0][0];
  const words = line.replace(url,' ').trim();
  if (/不(?:用|要|必|许|能|需要|可以|允许|执行|去|想|打开|点击|签到|领取)|别|取消|禁止|停止|如果|假设|能否|能不能|可不可以|怎么|如何|为什么|是否可以|示例|教程|[?？]|[吗呢么]$|每天|每周|工作日|定时/.test(words)) return;
  if (!/^(?:麻烦你|请你|请|帮我|替我|给我|自动|去|在|到|用|使用|通过|现在|立即|浏览器|网页|打开|查看|访问|浏览|监测|监控|跟踪|检查|签到|领取|点击|点开|点按|领福利|每日签到|登录后|已登录|总结|概括|提炼)/.test(words)) return;
  const summarize = /总结|概括|提炼|摘要/.test(words);
  const readOnly = /(?:查看|看看|查询|检查|了解).*(?:签到|打卡|领取|福利)|(?:签到|领取)(?:规则|说明|状态|记录|结果|条件|时间|页面|页|入口)/.test(words);
  const checkin = !readOnly && /签到|打卡/.test(words);
  const claim = !readOnly && /领取|领福利|领积分|领奖/.test(words);
  const watch = /监测|跟踪|监控|有无变化|是否(?:有)?(?:更新|变化)|变化时/.test(words);
  const click = /点击|点开|点按/.test(words);
  if (!checkin && !claim && !watch && !click && !summarize && !/打开|浏览|访问|查看|看看|查询|检查/.test(words)) return;
  const action = summarize ? 'summarize' : watch ? 'watch' : checkin ? 'checkin' : claim ? 'claim' : click ? 'click' : 'open';
  const via = words.match(/(?:进入|先打开|先点击|先点开|先点按)\s*[「“"]([^」”"]+)[」”"]/u);
  const target = via ? words.replace(via[0],'') : words;
  const label = target.match(/(?:点击|点开|点按|按钮|关注|链接)\s*[「“"]([^」”"]+)[」”"]/u)?.[1];
  const success = words.match(/(?:成功提示|成功标志|成功文字)[：:\s]*[「“"]([^」”"]+)[」”"]/u)?.[1];
  if (via && (action === 'open' || action === 'click') && !label) {
    return {plan:{action:'click',url,label:via[1]},signedIn:/登录|我的账号/.test(words)};
  }
  return {plan:{action,url,label,via:via?.[1],success},signedIn:isReward(action) || /登录|我的账号/.test(words)};
}

export function compact(text: string, max = 160) {
  return Array.from(text.slice(0, max * 4).replace(/\s+/gu,' ').replace(/\p{C}/gu, '').trim()).slice(0,max).join('');
}
export function gate(text: string, url: string, passwordVisible: boolean): 'verify' | 'login' | undefined {
  if (/人机验证|安全验证|完成验证|滑动验证|滑块验证|验证码登录|请验证您是人类|verify you are human|captcha|security challenge|checking your browser/i.test(text)) return 'verify';
  if (passwordVisible || /\/(?:login|sign-in|signin|passport|oauth2?|authorize)(?:[/?#]|$)/i.test(url) ||
      /请先登录|登录后(?:才能|可|再|查看|领取|签到)|登录已(?:过期|失效)|重新登录|扫码登录|登录以继续|sign in to continue|please (?:log|sign) in|session expired/i.test(text)) return 'login';
}

export function rewardVisible(plan: BrowserPlan, text: string) {
  const lines = text.split(/[\r\n。！!；]+/u).map(s=>s.trim()).filter(s=>s.length > 0 && s.length <= 120 &&
    !/失败|未成功|未签到|尚未|未领取|不能|无法|并非|如果|示例|例如|规则|攻略|教程|签到成功后|领取成功后|(?:fail|not |unsuccessful|example)/i.test(s));
  if (plan.success) return lines.some(line=>line === plan.success);
  const pattern = plan.action === 'checkin'
    ? /^(?:您|你)?(?:今天|今日|本日)?(?:已经?签到(?:成功)?|签到成功|打卡成功|checked in|check.in successful)(?:$|[，,！!。.\s+])/i
    : /^(?:您|你)?(?:今天|今日|本日)?(?:已经?领取(?:成功)?|领取成功|已领完今日奖励|claimed|reward claimed|claim successful)(?:$|[，,！!。.\s+])/i;
  return lines.some(line=>pattern.test(line));
}

export function costsMoneyOrChangesAccount(nearby: string) {
  return dangerous.test(nearby) || /(?:花费|扣减|支付|需用|需要)\s*\d+\s*(?:元|积分|金币|点)/.test(nearby);
}
