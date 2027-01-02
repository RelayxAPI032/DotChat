import { lookup } from 'node:dns/promises';
import { createServer } from 'node:http';
import { connect, type Socket } from 'node:net';
import type { Duplex } from 'node:stream';
import ipaddr from 'ipaddr.js';

export function publicAddress(raw: string) {
  if (raw.includes('%') || !ipaddr.isValid(raw)) return false;
  const address = ipaddr.parse(raw);
  if (address.range() !== 'unicast') return false;
  // Do not tunnel IPv4-mapped IPv6, NAT64 or non-global IPv6 ranges.
  return address.kind() === 'ipv4' || (address.toByteArray()[0] & 0xe0) === 0x20;
}

// Browser routing alone misses follow-up redirects. The CONNECT tunnel checks
// every TCP destination and connects to the exact public address it validated.
// Chromium still performs end-to-end TLS with the original host and certificate.
export async function browserTunnel(hosts: ReadonlySet<string>) {
  const sockets = new Set<Duplex>();
  let closed = false;
  const server = createServer({headersTimeout: 5000}, (_, res) => res.writeHead(403).end());
  function track(socket: Socket) {
    sockets.add(socket);
    socket.on('error', () => socket.destroy());
    socket.once('close', () => sockets.delete(socket));
    socket.setTimeout(30_000, () => socket.destroy());
  }
  server.maxConnections = 48;
  server.on('connection', track);
  server.on('upgrade', (_, socket) => socket.destroy());
  server.on('connect', (req, client, head) => {
    const match = /^([a-z0-9.-]+):443$/i.exec(req.url ?? '');
    const host = match?.[1].toLowerCase();
    if (!host || !hosts.has(host) || closed) { client.destroy(); return; }
    void lookup(host,{all:true,order:'ipv4first'}).then(addresses=>{
      if (closed || client.destroyed) return;
      if (!addresses.length || addresses.some(item=>!publicAddress(item.address))) { client.destroy(); return; }
      const upstream = connect({host: addresses[0].address,port:443});
      track(upstream);
      client.once('close', ()=>upstream.destroy());
      upstream.once('close', ()=>client.destroy());
      upstream.once('connect', ()=>{
        if (closed || client.destroyed) { upstream.destroy(); return; }
        client.write('HTTP/1.1 200 Connection Established\r\n\r\n');
        if (head.length) upstream.write(head);
        client.pipe(upstream).pipe(client);
      });
    }).catch(()=>client.destroy());
  });
  await new Promise<void>((resolve,reject)=>{
    server.once('error',reject);
    server.listen(0,'127.0.0.1',resolve);
  });
  const address = server.address();
  if (!address || typeof address === 'string') { server.close(); throw Error('浏览器网络不可用'); }
  return {
    proxy:{server:'http://127.0.0.1:' + address.port, bypass:'<-loopback>'},
    close() {
      if (closed) return;
      closed = true;
      server.close();
      for (const socket of sockets) socket.destroy();
      sockets.clear();
    }
  };
}
