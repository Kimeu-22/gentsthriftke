const https = require('https');
const url = 'https://localhost:3000/health';

const opts = new URL(url);
opts.rejectUnauthorized = false;

const req = https.request(opts, res => {
  console.log('status', res.statusCode);
  let body = '';
  res.on('data', d=> body += d.toString());
  res.on('end', ()=> console.log('body', body));
});
req.on('error', e => console.error('error', e));
req.end();
