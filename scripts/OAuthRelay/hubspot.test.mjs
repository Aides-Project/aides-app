import test from 'node:test';
import assert from 'node:assert/strict';
import {createRelay} from './relay.mjs';
import {digest,nonce} from './products.mjs';

const resource = 'https://mcp.hubspot.com', issuer = 'https://relay.example/oauth/v1/testing/hubspot/42';
const upstreamScopes = ['oauth','crm.objects.deals.read'];
const config = {id:'hubspot',origin:'https://relay.example',clientID:'fixture-hubspot',environment:'testing',review:42,
  client:nonce(),secret:nonce(),approved:true,expires:Math.floor(Date.now()/1000)+3600,appID:100,
  scopes:['read'],upstreamScopes};
const server = {issuer:resource,authorization_endpoint:resource+'/oauth/authorize/user',
  token_endpoint:resource+'/oauth/v3/token',introspection_endpoint:resource+'/oauth/v3/token/introspect',
  scopes_supported:[],code_challenge_methods_supported:['S256'],response_modes_supported:['query'],
  response_types_supported:['code'],token_endpoint_auth_methods_supported:['client_secret_post'],
  introspection_endpoint_auth_methods_supported:['client_secret_post'],
  introspection_endpoint_token_types_supported:['access_token','refresh_token','client_credentials'],
  grant_types_supported:['authorization_code','refresh_token','client_credentials']};
const metadata = {resource,authorization_servers:[resource],scopes_supported:[]};
const verifier = nonce()+nonce().slice(0,21), desktopState = nonce()+nonce().slice(0,21);
const redirect = 'http://127.0.0.1:38776/oauth/hubspot';
const query = {response_type:'code',code_challenge_method:'S256',state:desktopState,
  redirect_uri:redirect,code_challenge:digest(verifier),client_id:config.clientID,scope:'read',resource};

function fixture(t) {
  const changes = {server:{},metadata:{},info:{},token:{}};
  const requests = [], admissions = [];
  const providerRefresh = nonce();
  let current;
  const relay = createRelay(config,{
    permits:args => {
      admissions.push(args);
      return args.principal === 'tester' && args.resource === resource &&
        (!args.subject || !changes.refuseSubject);
    },
    send:async (url,opts) => {
      requests.push({url,...opts});
      if (url === resource+'/.well-known/oauth-protected-resource') return Response.json({...metadata,...changes.metadata});
      if (url === resource+'/.well-known/oauth-authorization-server') return Response.json({...server,...changes.server});
      if (url === server.token_endpoint) {
        current = nonce();
        return Response.json({token_type:'bearer',expires_in:1800,access_token:current,refresh_token:providerRefresh,
          scopes:upstreamScopes,hub_id:123,...changes.token});
      }
      if (url === server.introspection_endpoint) {
        if (changes.timeout) throw new Error('simulated interruption');
        return Response.json({active:true,hub_id:123,user_id:456,client_id:config.client,app_id:100,
          scopes:upstreamScopes,token_use:'access_token',expires_in:1717,token_type:'Bearer',token:current,
          aud:resource,user:'untrusted@example.invalid',...changes.info});
      }
      throw new Error('unapproved endpoint');
    }
  });
  t.after(()=>relay.close());
  function start(fields=query) {
    return relay.handle(new Request(issuer+'/authorize?'+new URLSearchParams(fields)),'tester');
  }
  async function code() {
    const startReply = await start();
    assert.equal(startReply.status,303);
    const authorize = new URL(startReply.headers.get('location'));
    const cookie = startReply.headers.get('set-cookie').split(';')[0];
    const callback = await relay.handle(new Request(issuer+'/callback?'+new URLSearchParams({
      state:authorize.searchParams.get('state'),code:nonce(),iss:resource
    }),{headers:{cookie}}),'tester');
    const ret = new URL(callback.headers.get('location'));
    assert.equal(ret.searchParams.get('state'),desktopState);
    assert.equal(ret.searchParams.get('iss'),issuer);
    return {authorize,fields:{client_id:config.clientID,grant_type:'authorization_code',resource,
      code:ret.searchParams.get('code'),code_verifier:verifier,redirect_uri:redirect}};
  }
  function post(fields,path='/token') {
    return relay.handle(new Request(issuer+path,{method:'POST',headers:{'content-type':'application/x-www-form-urlencoded'},
      body:new URLSearchParams(fields)}));
  }
  return {start,code,post,changes,requests,admissions,providerRefresh};
}
const renewal = grant => ({resource,client_id:config.clientID,grant_type:'refresh_token',refresh_token:grant.refresh_token});

test('HubSpot user grant keeps desktop and vendor PKCE separate, pins resource and rotates opaque handles',async t=>{
  const {code,post,requests,admissions,providerRefresh} = fixture(t);
  const {authorize,fields} = await code();
  const params = authorize.searchParams;
  assert.equal(authorize.origin+authorize.pathname,server.authorization_endpoint);
  assert.equal(params.get('redirect_uri'),issuer+'/callback');
  assert.equal(params.get('resource'),resource);
  assert.equal(params.get('client_id'),config.client);
  assert.equal(params.get('code_challenge_method'),'S256');
  assert.notEqual(params.get('code_challenge'),query.code_challenge);
  assert.equal(params.has('scope'),false);
  assert.equal(params.has('client_secret'),false);
  const first = await (await post(fields)).json();
  assert.deepEqual(Object.keys(first).sort(),['access_token','aud','expires_in','iss','refresh_token','scope','sub','token_type']);
  assert.equal(first.aud,resource);
  assert.equal(first.iss,issuer);
  assert.equal(first.scope,'read');
  assert.equal(first.sub,'123:456');
  assert.equal(first.token_type,'Bearer');
  assert.ok(first.expires_in > 0 && first.expires_in <= 1717);
  assert.match(first.refresh_token,/^[A-Za-z0-9_-]{43}$/);
  assert.notEqual(first.refresh_token,providerRefresh);
  assert.equal((await post({...renewal(first),resource:resource+'/'})).status,400);
  assert.equal((await post({...renewal(first),scope:'read'})).status,400);
  const second = await (await post(renewal(first))).json();
  assert.equal(second.sub,first.sub);
  assert.notEqual(second.refresh_token,first.refresh_token);
  assert.equal((await post(renewal(first))).status,400);
  assert.equal((await post({token_type_hint:'refresh_token',client_id:config.clientID,token:second.refresh_token},'/revoke')).status,501);
  assert.equal((await post(renewal(second))).status,400);
  assert.equal(requests.length,10);
  const posts = requests.filter(r=>r.method==='POST');
  assert.deepEqual(posts.map(r=>r.url),[server.token_endpoint,server.introspection_endpoint,server.token_endpoint,server.introspection_endpoint]);
  for (const r of requests) {
    assert.equal(r.redirect,'error');
    assert.equal(r.headers.authorization,undefined);
    if (r.method === 'GET') assert.equal(r.body,undefined);
  }
  const forms = posts.map(r=>Object.fromEntries(new URLSearchParams(r.body)));
  for (const form of forms) {
    assert.equal(form.client_id,config.client);
    assert.equal(form.client_secret,config.secret);
    assert.equal(form.scope,undefined);
  }
  assert.equal(digest(forms[0].code_verifier),params.get('code_challenge'));
  assert.equal(forms[0].resource,resource);
  assert.equal(forms[2].resource,resource);
  assert.equal(forms[2].refresh_token,providerRefresh);
  assert.equal(forms[1].token_type_hint,'access_token');
  assert.equal(forms[1].access_token,first.access_token);
  assert.equal(forms[3].access_token,second.access_token);
  assert.ok(admissions.filter(x=>x.subject === first.sub).length >= 2);
});

test('HubSpot refuses unreviewed scopes and bad issuer, resource or discovery before credentials leave',async t=>{
  for (const change of [{appID:undefined},{upstreamScopes:[]},{upstreamScopes:[...upstreamScopes,'crm.objects.deals.write']},
    {upstreamScopes:[...upstreamScopes,'crm.objects.contacts.sensitive.read']},{scopes:['read','write']},{origin:resource}])
    assert.throws(()=>createRelay({...config,...change},{permits:()=>true}));
  const {start,code,changes,requests,post} = fixture(t);
  const {resource:ignored,...missing} = query;
  for (const bad of [missing,{...query,resource:resource+'/'},{...query,scope:'crm.objects.deals.read'}])
    assert.equal((await start(bad)).status,400);
  assert.equal(requests.length,0);
  changes.metadata.authorization_servers = ['https://other.example'];
  assert.equal((await start()).status,400);
  changes.metadata = {};
  const {fields} = await code();
  assert.equal((await post({...fields,resource:'https://other.example'})).status,400);
  changes.server.introspection_endpoint = 'https://other.example';
  assert.equal((await post(fields)).status,400);
  assert.ok(requests.every(r=>r.method==='GET'));
});

test('HubSpot rejects inactive, ambiguous and widened grants without disclosing metadata',async t=>{
  for (const bad of [{active:false},{token_use:'refresh_token'},{token:'other'},{app_id:200},{client_id:'another'},
    {hub_id:321},{user_id:0},{user_id:1e18},{aud:undefined},{aud:resource+'/'},{aud:[resource,'other']},
    {scopes:[]},{scopes:[...upstreamScopes,'crm.objects.contacts.write']},{expires_in:0},
    {signed_access_token:{hubId:123,userId:456,appId:100,isUserLevel:false}}]) {
    const {changes,code,post} = fixture(t);
    changes.info = bad;
    const reply = await post((await code()).fields);
    assert.equal(reply.status,400);
    assert.deepEqual(await reply.json(),{error:'invalid_grant'});
  }
});

test('HubSpot refresh rechecks user and portal identity, interruption or lost admission fails closed',async t=>{
  for (const change of [{info:{user_id:457}},{info:{hub_id:124},token:{hub_id:124}},
    {timeout:true},{token:{scopes:['crm.objects.deals.write']}},{refuseSubject:true}]) {
    const {changes,code,post} = fixture(t);
    const first = await (await post((await code()).fields)).json();
    assert.equal(first.sub,'123:456');
    Object.assign(changes,change);
    assert.equal((await post(renewal(first))).status,400);
    assert.equal((await post(renewal(first))).status,400);
  }
});
