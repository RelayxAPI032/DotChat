import { createInterface } from 'node:readline/promises';
import { realpathSync } from 'node:fs';
import { resolve } from 'node:path';
import { checkedURL } from './browserRules.js';
import { SiteAccounts, SiteSession, siteConfig } from './browserSession.js';

// Optional helper for sites requiring keyboard entry. Run on the user's
// graphical Linux desktop, never through chat or with credentials in argv.
process.umask(0o077);
async function login() {
  const config = siteConfig();
  if (!process.stdin.isTTY || !process.stdout.isTTY || process.argv.length !== 3 || !config.hosts.size) {
    throw Error('需要交互式终端、站点授权和一个登录地址。');
  }
  const url = checkedURL(process.argv[2],config.hosts);
  const accounts = new SiteAccounts(realpathSync(resolve(process.env.DOTCHAT_DATA || 'data')));
  const previous = accounts.info(url.hostname);
  const session = new SiteSession(config,url.hostname,true);
  const cli = createInterface({input:process.stdin,output:process.stdout});
  const timer = setTimeout(()=>{cli.close();void session.close();},600_000);
  try {
    console.log('请只在浏览器窗口中登录网站，不要向终端、聊天或脚本提供密码和验证码。');
    if (previous) console.log('保存会替换该站点的登录，旧任务需要重新确认账号。');
    await session.start(url.href,undefined,true);
    const confirm = await cli.question('确认已在 ' + url.hostname + ' 登录并核对账号后，输入 SAVE 保存，其他输入取消。\n');
    if (confirm.trim() !== 'SAVE') return;
    const previews = await cli.question('保存登录后的网页摘要和截图？可能包含个人信息，所有配对设备可见。输入 YES 开启，默认关闭。\n');
    const state = await session.read();
    if (state.gate) { console.error('仍停留在登录或验证页，未保存。'); process.exitCode=1; return; }
    if (accounts.info(url.hostname)?.id !== previous?.id) {
      console.error('其他设备已变更此登录，本次未覆盖。');
      process.exitCode=1;
      return;
    }
    await accounts.save(url.hostname,session.context,undefined,previews.trim() === 'YES',
      ()=>accounts.info(url.hostname)?.id === previous?.id);
    console.log('已保存。请在 DotChat 的「网站账号」中核对，并重新确认关联任务。');
  } finally {
    clearTimeout(timer);
    cli.close();
    await session.close();
  }
}

login().catch(()=>{
  console.error('登录未完成。请检查桌面会话、Chromium、授权域名、数据目录和登录地址。');
  process.exitCode=1;
});
