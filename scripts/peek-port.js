const net = require('net');
const host = '127.0.0.1';
const port = 3000;
const s = net.createConnection({ host, port }, () => {
  console.log('connected, sending probe...');
  // send a simple HTTP GET probe
  s.write('GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n');
});
let collected = '';
s.on('data', d => { collected += d.toString('utf8'); });
s.on('end', () => { console.log('remote closed, first bytes:\n', collected.slice(0, 200)); process.exit(0); });
s.on('error', e => { console.error('error', e); process.exit(2); });
setTimeout(()=>{ console.log('timeout, received so far:\n', collected.slice(0,200)); process.exit(0); }, 3000);
