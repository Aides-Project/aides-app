import {test} from 'node:test';
import assert from 'node:assert/strict';
import {createHmac} from 'node:crypto';
import {nonce,digest} from './products.mjs';
import {createRelay} from './relay.mjs';

const catalog = ['read_products','read_inventory'];
const expanded = [...catalog,'read_orders'];
const config = {id:'shopify',origin:'https://relay.example',environment:'testing',review:18,
  clientID:'fixture-shopify',client:nonce(),secret:nonce(),approved:true,
  expires:Math.trunc(Date.now()/1000)+600,shop:'demo.myshopify.com',storeHandle:'demo',
  scopes:expanded,protectedOrdersReviewed:true,managedInstallation:true};
const issuer = config.origin+'/oauth/v1/testing/shopify/18';
const desktop = 'http://127.0.0.1:53210/oauth/shopify';
const random64 = () => nonce()+nonce().slice(0,21);

// The handler exercises the complete browser, callback and desktop exchange.
// The mock merchant alone changes the store's live installation.
function fixture(t,changes={}) {
  const merchant = {installed:catalog,requests:[]};
  const relay = createRelay({...config,...changes},{
    permits:({principal})=>principal === 'member',
    canManageShopifyOrders:async input=>{
      assert.deepEqual(input,{principal:input.principal,issuer,clientID:config.clientID,shop:config.shop,
        storeHandle:config.storeHandle,optionalScopes:['read_orders']});
      return input.principal === 'admin';
    },
    send:async (url,init)=>{
      merchant.requests.push(url);
      assert.equal(init.method,'POST');
      assert.equal(init.redirect,'error');
      assert.equal(init.cache,'no-store');
      assert.equal(init.credentials,'omit');
      const body = JSON.parse(init.body);
      if (url === 'https://demo.myshopify.com/admin/oauth/access_token') {
        assert.deepEqual(body,{client_id:config.client,client_secret:config.secret,code:merchant.code});
        merchant.token = nonce();
        return Response.json({access_token:merchant.token,expires_in:1800,associated_user:{id:712},
          scope:merchant.installed.join(','),associated_user_scope:merchant.installed.join(','),...merchant.override});
      }
      assert.equal(url,'https://demo.myshopify.com/admin/api/2026-10/graphql.json');
      assert.equal(init.headers['X-Shopify-Access-Token'],merchant.token);
      assert.deepEqual(body,{query:'query RelayInstallation { shop { myshopifyDomain } currentAppInstallation { accessScopes { handle } } }'});
      if (merchant.timeout) throw new Error('timeout');
      return Response.json({data:{shop:{myshopifyDomain:config.shop},currentAppInstallation:{
        accessScopes:merchant.installed.map(handle=>({handle}))}},...merchant.reply});
    }
  });
  t.after(()=>relay.close());
  async function login(selection,invalidSignature=false) {
    const verifier = random64(), state = random64();
    const query = {client_id:config.clientID,response_type:'code',redirect_uri:desktop,
      code_challenge:digest(verifier),code_challenge_method:'S256',state,scope:selection.join(' ')};
    const start = await relay.handle(new Request(issuer+'/authorize?'+new URLSearchParams(query)),'member');
    if (!start.headers.has('location')) return start;
    const provider = new URL(start.headers.get('location'));
    assert.equal(provider.origin+provider.pathname,'https://demo.myshopify.com/admin/oauth/authorize');
    assert.equal(provider.searchParams.get('grant_options[]'),'per-user');
    assert.equal(provider.searchParams.get('scope'),selection.join(','));
    assert.equal(provider.searchParams.has('optional_scopes'),false);
    const cookie = start.headers.get('set-cookie').split(';')[0];
    merchant.code = nonce();
    const fields = {code:merchant.code,shop:config.shop,state:provider.searchParams.get('state'),
      timestamp:String(Math.floor(Date.now()/1000))};
    const signed = Object.keys(fields).sort().map(key=>key+'='+fields[key]).join('&');
    fields.hmac = createHmac('sha256',invalidSignature ? nonce() : config.secret).update(signed).digest('hex');
    const callback = await relay.handle(new Request(issuer+'/callback?'+new URLSearchParams(fields),
      {headers:{cookie}}),'member');
    if (!callback.headers.has('location')) return callback;
    const result = new URL(callback.headers.get('location'));
    assert.equal(result.searchParams.get('iss'),issuer);
    assert.equal(result.searchParams.get('state'),state);
    return relay.handle(new Request(issuer+'/token',{method:'POST',
      headers:{'content-type':'application/x-www-form-urlencoded'},body:new URLSearchParams({
        client_id:config.clientID,grant_type:'authorization_code',redirect_uri:desktop,
        code_verifier:verifier,code:result.searchParams.get('code')})}));
  }
  async function allowed(selection) {
    const response = await login(selection);
    assert.equal(response.status,200);
    const result = await response.json();
    assert.equal(result.access_token,merchant.token);
    assert.equal(result.scope,selection.join(' '));
    assert.equal(result.sub,config.shop+':712');
    assert.equal(Object.hasOwn(result,'refresh_token'),false);
  }
  async function denied(selection,invalidSignature) {
    const response = await login(selection,invalidSignature);
    assert.equal(response.status,400);
    assert.deepEqual(await response.json(),{error:'invalid_grant'});
  }
  return {relay,merchant,allowed,denied};
}

test('Shopify catalog-only registration cannot initiate, request or inherit orders',async t=>{
  const {relay,merchant,allowed,denied} = fixture(t,{scopes:catalog,protectedOrdersReviewed:false});
  assert.equal((await relay.requestShopifyOrders('admin')).status,403);
  await denied(expanded);
  assert.equal(merchant.requests.length,0);
  await allowed(catalog);
  merchant.installed = expanded;
  merchant.override = {associated_user_scope:catalog.join(',')};
  await denied(catalog);
});

test('Shopify managed orders require live admin opt-in, then fresh per-user proof after each change',async t=>{
  const {relay,merchant,allowed,denied} = fixture(t);
  await allowed(catalog);
  await denied(expanded);
  const calls = merchant.requests.length;
  assert.equal((await relay.requestShopifyOrders('member')).status,403);
  const decision = await relay.requestShopifyOrders('admin');
  assert.equal(decision.status,303);
  assert.equal(decision.headers.get('location'),
    'https://admin.shopify.com/store/demo/oauth/install?client_id='+config.client+'&optional_scopes=read_orders');
  assert.equal(decision.headers.get('cache-control'),'no-store');
  assert.equal(decision.headers.get('referrer-policy'),'no-referrer');
  assert.equal(calls,merchant.requests.length);
  // Merchant declined. A redirect alone grants nothing.
  await denied(expanded);
  await allowed(catalog);
  merchant.installed = expanded;
  await allowed(expanded);
  // Merchant revoked. Even a stale code exchange claiming both grants is rejected.
  merchant.installed = catalog;
  merchant.override = {scope:expanded.join(','),associated_user_scope:expanded.join(',')};
  await denied(expanded);
  assert.ok(merchant.requests.at(-1).endsWith('/graphql.json'));
  merchant.override = {};
  await denied(expanded);
  await allowed(catalog);
});

test('Shopify exact user ceiling permits narrower staff, never masks an overbroad bearer',async t=>{
  const {merchant,allowed,denied} = fixture(t);
  merchant.installed = expanded;
  await denied(catalog);
  merchant.override = {associated_user_scope:catalog.join(',')};
  await allowed(catalog);
  await denied(expanded);
});

test('Shopify rejects stale, missing, duplicate, malformed and cross-store evidence',async t=>{
  const {merchant,denied} = fixture(t);
  await denied(catalog,true);
  assert.equal(merchant.requests.length,0);
  for (const override of [{scope:catalog.join(',')+',write_products'},{scope:catalog.join(',')+',read_all_orders'},
    {scope:catalog.join(',')+',read_inventory'},{associated_user_scope:'read_products,read_products'},
    {associated_user:null},{refresh_token:nonce()},{scope:null}]) {
    merchant.override = override;
    await denied(catalog);
  }
  merchant.override = {};
  for (const reply of [{errors:[{message:'private'}]},{data:null},
    {data:{shop:{myshopifyDomain:'other.myshopify.com'},currentAppInstallation:{accessScopes:catalog.map(handle=>({handle}))}}},
    {data:{shop:{myshopifyDomain:config.shop},currentAppInstallation:{accessScopes:catalog.map(()=>({handle:'read_products'}))}}}]) {
    merchant.reply = reply;
    await denied(catalog);
  }
  merchant.reply = {};
  merchant.timeout = true;
  await denied(catalog);
});

test('Shopify managed requests require separate reviews, a fixed handle and a live gateway',async t=>{
  const services = {permits:()=>true};
  for (const changes of [{managedInstallation:false},{protectedOrdersReviewed:false},
    {storeHandle:'../other'},{storeHandle:undefined},{scopes:['read_orders']}])
    assert.throws(()=>createRelay({...config,...changes},services));
  const absent = createRelay(config,services);
  t.after(()=>absent.close());
  assert.equal((await absent.requestShopifyOrders('admin')).status,403);
  const {relay} = fixture(t);
  assert.equal((await relay.requestShopifyOrders()).status,403);
  relay.close();
  assert.equal((await relay.requestShopifyOrders('admin')).status,403);
});
