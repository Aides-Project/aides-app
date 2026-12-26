import test from 'node:test';
import assert from 'node:assert/strict';
import {createServer} from 'node:http';
import {once} from 'node:events';
import {createRelay} from './relay.mjs';
import {nonce,digest} from './products.mjs';

// The transport adapter maps only the two reviewed test hosts to this ephemeral
// loopback listener. Browser redirects are inspected manually, never followed.
test('HTTP replay carries one synthetic Polar consent through login, refresh and logout', async t => {
  const origin = 'https://relay.example';
  const issuer = origin+'/oauth/v1/testing/polar/1';
  const clientID = 'fixture-polar';
  const calls = [];
  const client = nonce(), secret = nonce();
  const server = createServer(async (req,res) => {
    const chunks = [];
    for await (const chunk of req) chunks.push(chunk);
    const body = Buffer.concat(chunks);
    if (req.url === '/vendor/token') {
      const fields = new URLSearchParams(body.toString());
      if (req.headers.authorization !== 'Basic '+Buffer.from(client+':'+secret).toString('base64') ||
          fields.has('client_secret')) return res.writeHead(400).end();
      calls.push(fields.get('grant_type'));
      res.writeHead(200,{'content-type':'application/json'});
      return res.end(JSON.stringify({access_token:nonce(),refresh_token:nonce(),scope:'sleep:read',
        expires_in:3600,token_type:'bearer'}));
    }
    const request = new Request(origin+req.url,{method:req.method,headers:req.headers,
      body:req.method === 'POST' ? body : undefined});
    const result = await relay.handle(request,'admitted-user');
    res.writeHead(result.status,Object.fromEntries(result.headers));
    res.end(Buffer.from(await result.arrayBuffer()));
  });
  server.listen(0,'127.0.0.1');
  await once(server,'listening');
  t.after(() => server.close());
  const local = 'http://127.0.0.1:'+server.address().port;
  const relay = createRelay({id:'polar',origin,environment:'testing',review:1,clientID,
    client,secret,approved:true,expires:Math.floor(Date.now()/1000)+1200,scopes:['sleep:read']},{
    permits:({principal})=>principal === 'admitted-user',
    send:(url,init) => {
      assert.equal(url,'https://auth.polar.com/oauth/token');
      return fetch(local+'/vendor/token',init);
    }
  });
  t.after(() => relay.close());
  const verifier = nonce()+nonce().slice(0,21), state = nonce()+nonce().slice(0,21);
  const redirect = 'http://127.0.0.1:49001/oauth/polar';
  const start = await fetch(local+'/oauth/v1/testing/polar/1/authorize?'+new URLSearchParams({
    client_id:clientID,scope:'sleep:read',redirect_uri:redirect,state,response_type:'code',
    code_challenge:digest(verifier),code_challenge_method:'S256'
  }),{redirect:'manual'});
  assert.equal(start.status,303);
  const url = new URL(start.headers.get('location'));
  assert.equal(url.origin,'https://auth.polar.com');
  assert.equal(url.searchParams.get('redirect_uri'),issuer+'/callback');
  const finish = await fetch(local+'/oauth/v1/testing/polar/1/callback?'+new URLSearchParams({
    code:nonce(),state:url.searchParams.get('state')
  }),{headers:{cookie:start.headers.get('set-cookie').split(';')[0]},redirect:'manual'});
  const response = new URL(finish.headers.get('location'));
  assert.equal(response.searchParams.get('state'),state);
  assert.equal(response.searchParams.get('iss'),issuer);
  function post(data,action='token') {
    return fetch(local+'/oauth/v1/testing/polar/1/'+action,{method:'POST',redirect:'error',
      headers:{'content-type':'application/x-www-form-urlencoded'},body:new URLSearchParams({client_id:clientID,...data})});
  }
  const first = await (await post({grant_type:'authorization_code',code_verifier:verifier,
    redirect_uri:redirect,code:response.searchParams.get('code')})).json();
  assert.match(first.sub,/^polar-[\w-]{43}$/);
  const second = await (await post({grant_type:'refresh_token',refresh_token:first.refresh_token})).json();
  assert.equal(first.sub,second.sub);
  assert.notEqual(first.access_token,second.access_token);
  assert.equal((await post({token_type_hint:'refresh_token',token:second.refresh_token},'revoke')).status,501);
  assert.equal((await post({grant_type:'refresh_token',refresh_token:second.refresh_token})).status,400);
  assert.deepEqual(calls,['authorization_code','refresh_token']);
});
