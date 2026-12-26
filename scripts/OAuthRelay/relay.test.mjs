import {test} from 'node:test';
import assert from 'node:assert/strict';
import {nonce,digest} from './products.mjs';
import {createRelay} from './relay.mjs';

const base = {id:'feishu',origin:'https://relay.example',environment:'testing',review:17,
  clientID:'fixture-feishu',client:nonce(),secret:nonce(),approved:true,
  expires:Math.trunc(Date.now()/1000)+600,scopes:['docx:document:readonly','offline_access']};
const issuer = base.origin+'/oauth/v1/testing/feishu/17';
const verifier = nonce()+nonce().slice(0,21);
const desktop = {client_id:base.clientID,response_type:'code',code_challenge:digest(verifier),
  redirect_uri:'http://127.0.0.1:53210/oauth/feishu',scope:base.scopes.join(' '),
  state:nonce()+nonce().slice(0,21),code_challenge_method:'S256'};
function fixture(t) {
  let active = true;
  const upstream = [];
  const relay = createRelay(base,{permits:async ({principal,issuer:iss}) => active && principal === 'tester' && iss === issuer,
    send:async (url,request) => {
      assert.equal(url,'https://open.feishu.cn/open-apis/authen/v2/oauth/token');
      const body = JSON.parse(request.body);
      assert.equal(body.client_secret,base.secret);
      assert.equal(body.redirect_uri ?? issuer+'/callback',issuer+'/callback');
      if (body.grant_type === 'refresh_token') assert.equal(body.refresh_token,upstream.at(-1).refresh_token);
      const result = {code:0,token_type:'Bearer',access_token:nonce(),refresh_token:nonce(),scope:base.scopes[0],expires_in:3600};
      upstream.push(result);
      return Response.json(result);
    }});
  t.after(() => relay.close());
  const start = (changes={},person='tester') => relay.handle(new Request(issuer+'/authorize?'+
    new URLSearchParams({...desktop,...changes})),person);
  async function begin() {
    const response = await start();
    const target = new URL(response.headers.get('location'));
    assert.equal(target.hostname,'accounts.feishu.cn');
    const state = target.searchParams.get('state');
    const cookie = response.headers.get('set-cookie').split(';')[0];
    assert.notEqual(state,desktop.state);
    assert.notEqual(target.searchParams.get('code_challenge'),desktop.code_challenge);
    const code = nonce();
    async function finish(person='tester',cookies=cookie,query={code},path=issuer) {
      return await relay.handle(new Request(path+'/callback?'+new URLSearchParams({...query,state}),{headers:{cookie:cookies}}),person);
    }
    async function redeemable() {
      const response = await finish();
      const redirect = new URL(response.headers.get('location'));
      assert.equal(redirect.searchParams.get('state'),desktop.state);
      assert.equal(redirect.searchParams.get('iss'),issuer);
      assert.notEqual(redirect.searchParams.get('code'),code);
      return {grant_type:'authorization_code',redirect_uri:desktop.redirect_uri,
        code_verifier:verifier,code:redirect.searchParams.get('code')};
    }
    return {finish,redeemable};
  }
  function post(input,path='/token') {
    return relay.handle(new Request(issuer+path,{method:'POST',
      headers:{'content-type':'application/x-www-form-urlencoded'},body:new URLSearchParams({client_id:base.clientID,...input})}));
  }
  return {upstream,start,begin,post,stop:()=>{ active=false; }};
}

test('admission, distribution, fixed loopback and S256 are mandatory',async t => {
  const {start,upstream} = fixture(t);
  assert.throws(() => createRelay({...base,approved:false},{permits:()=>true}));
  assert.throws(() => createRelay({...base,expires:1},{permits:()=>true}));
  assert.throws(() => createRelay(base,{}));
  for (const bad of [{scope:base.scopes[0]},{scope:desktop.scope+' extra'},{scope:'offline_access'},
    {client_id:'other'},{response_type:'token'},{code_challenge_method:'plain'},{state:'x'},
    {redirect_uri:'https://other.example'},{redirect_uri:desktop.redirect_uri+'/..'},
    {redirect_uri:desktop.redirect_uri.replace('feishu','lark')},{client_secret:nonce()}])
    assert.equal((await start(bad)).status,400);
  assert.equal((await start({},'outsider')).status,400);
  assert.equal(upstream.length,0);
});

test('browser binding, denial, one-shot callback and PKCE precede any exchange',async t => {
  const {begin,upstream,post} = fixture(t);
  assert.equal((await (await begin()).finish('other')).status,400);
  assert.equal((await (await begin()).finish('tester','')).status,400);
  const refusal = await (await begin()).finish('tester',undefined,{error:'access_denied'});
  assert.equal(new URL(refusal.headers.get('location')).searchParams.get('error'),'access_denied');
  const {finish,redeemable} = await begin();
  const input = await redeemable();
  assert.equal((await finish()).status,400);
  assert.equal((await post({...input,code_verifier:verifier.split('').reverse().join('')})).status,400);
  assert.equal((await post(input)).status,400);
  assert.equal(upstream.length,0);
});

test('one winner per code and refresh, no upstream secrets, precise withdrawal',async t => {
  const {begin,post,upstream} = fixture(t);
  const input = await (await begin()).redeemable();
  const results = await Promise.all([post(input),post(input)]);
  assert.deepEqual(results.map(x=>x.status).sort(),[200,400]);
  const grant = await results.find(x=>x.ok).json();
  assert.equal(grant.access_token,upstream[0].access_token);
  assert.notEqual(grant.refresh_token,upstream[0].refresh_token);
  assert.equal(grant.iss,issuer);
  assert.equal(grant.aud,base.clientID);
  assert.ok(grant.expires_in <= 600);
  const refresh = {grant_type:'refresh_token',refresh_token:grant.refresh_token};
  const renewed = await (await post(refresh)).json();
  assert.notEqual(renewed.refresh_token,grant.refresh_token);
  assert.equal((await post(refresh)).status,400);
  assert.equal((await post({token_type_hint:'refresh_token',token:renewed.refresh_token},'/revoke')).status,501);
  assert.equal((await post({...refresh,refresh_token:renewed.refresh_token})).status,400);
  assert.equal(upstream.length,2);
});

test('admission withdrawal before exchange leaves no network side effects',async t => {
  const {begin,post,upstream,stop} = fixture(t);
  const input = await (await begin()).redeemable();
  stop();
  assert.equal((await post(input)).status,400);
  assert.equal(upstream.length,0);
});

test('Shopify orders need independent approval and Polar never requests profile scope',() => {
  const options = {permits:()=>true};
  const shop = {...base,id:'shopify',shop:'demo.myshopify.com',scopes:['read_products','read_orders']};
  assert.throws(() => createRelay(shop,options));
  createRelay({...shop,protectedOrdersReviewed:true},options).close();
  assert.throws(() => createRelay({...shop,protectedOrdersReviewed:true,scopes:['read_all_orders']},options));
  assert.throws(() => createRelay({...base,id:'polar',scopes:['profile:read']},options));
});
