import { resolve } from 'node:path';
import qr from 'qrcode-terminal';
import { Auth } from './auth.js';

const usage = [
  'npm run pair -- https://example.org',
  'npm run pair -- --list',
  'npm run pair -- --revoke <device-id>',
  'npm run pair -- --revoke-all',
].join('\n');

function main(args: string[]) {
  const [action, id] = args;
  if (action === '--help' || action === '-h') return console.log(usage);
  let url: string | undefined;
  if (args.length === 1 && URL.canParse(action)) {
    const target = new URL(action);
    if (target.protocol !== 'https:' || target.username || target.password ||
        target.pathname !== '/' || target.search || target.hash) {
      throw new Error('请填写 HTTPS 服务地址，不含路径、查询参数、账号或密码。');
    }
    url = target.origin;
  } else if (!(args.length === 1 && ['--list', '--revoke-all'].includes(action)) &&
      !(args.length === 2 && action === '--revoke' && id)) {
    throw new Error(usage);
  }

  const auth = new Auth(resolve(process.env.DOTCHAT_DATA ?? 'data'));
  try {
    if (url) {
      const code = auth.issue();
      console.log('请使用 DotChat 扫码，或手动输入地址和配对码。');
      qr.generate(JSON.stringify({ url, code }), { small: true });
      console.log(url);
      console.log(code);
      console.log('配对码仅可使用一次，10 分钟有效。重新生成会使旧码失效，请勿分享。');
    } else if (action === '--list') {
      const devices = auth.list();
      if (!devices.length) console.log('暂无已配对设备。');
      for (const device of devices) console.log(device.id, new Date(device.created).toISOString());
    } else if (action === '--revoke') {
      if (!auth.revoke(id)) throw new Error('未找到该设备。');
      console.log('已撤销设备授权。');
    } else {
      auth.revokeAll();
      console.log('已撤销所有设备授权和未使用的配对码。');
    }
  } finally {
    auth.close();
  }
}

try {
  main(process.argv.slice(2));
} catch (error) {
  console.error(error instanceof Error ? error.message : '配对工具运行失败。');
  process.exitCode = 1;
}
