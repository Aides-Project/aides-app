import test from 'node:test';
import assert from 'node:assert/strict';
import {createRelay} from './relay.mjs';
import {digest,nonce} from './products.mjs';

const expires = Math.floor(Date.now()/1000)+3600;
const reader = {id:'miro',origin:'https://relay.example',clientID:'fixture-miro',environment:'testing',
  approved:true,client:nonce(),secret:nonce(),scopes:['boards:read'],review:1,expires};
const editor = {approved:true,client:nonce(),secret:nonce(),scopes:['boards:read','boards:write'],
  environment:'testing',review:2,expires:expires-1800};
const issuer = reader.origin+'/oauth/v1/testing/miro/1';
const verifier = nonce()+nonce().slice(0,21), redirect = 'http://127.0.0.1:38776/oauth/miro';
const desktop = {response_type:'code',code_challenge_method:'S256',code_challenge:digest(verifier),
  client_id:reader.clientID,redirect_uri:redirect,state:nonce()+nonce().slice(0,21)};
const refresh = handle => ({grant_type:'refresh_token',refresh_token:handle});
function fixture(t,miroEditor) {
  const calls = [], approvals = new Set([1,2]);
  let wrongGrant = false;
  const relay = createRelay({...reader,miroEditor},{
    permits:({upstreamReview}) => approvals.has(upstreamReview),
    send:async (url,{body}) => {
      if (url === 'https://api.miro.com/v2/oauth/revoke') {
        calls.push({withdraw:JSON.parse(body)});
        return new Response(null,{status:204});
      }
      assert.equal(url,'https://api.miro.com/v1/oauth/token');
      const form = Object.fromEntries(new URLSearchParams(body));
      const row = form.client_id === editor.client ? editor : reader;
      const access_token = nonce(), refresh_token = nonce();
      calls.push({form,access_token,refresh_token});
      const scopes = wrongGrant ? editor.scopes : row.scopes;
      return Response.json({access_token,refresh_token,token_type:'bearer',team_id:'87',user_id:'91',
        expires_in:3500,scope:scopes.join(' ')});
    }
  });
  t.after(()=>relay.close());
  function start(scope) {
    return relay.handle(new Request(issuer+'/authorize?'+new URLSearchParams({...desktop,scope})),'tester');
  }
  function post(fields,path='/token') {
    return relay.handle(new Request(issuer+path,{method:'POST',headers:{'content-type':'application/x-www-form-urlencoded'},
      body:new URLSearchParams({client_id:reader.clientID,...fields})}));
  }
  async function login(row) {
    const requested = row.scopes.join(' ');
    const first = await start(requested);
    assert.equal(first.status,303);
    const auth = new URL(first.headers.get('location'));
    assert.equal(auth.origin+auth.pathname,'https://miro.com/oauth/authorize');
    assert.equal(auth.searchParams.get('client_id'),row.client);
    assert.equal(auth.searchParams.has('scope'),false);
    assert.equal(auth.searchParams.has('client_secret'),false);
    const cookie = first.headers.get('set-cookie').split(';')[0];
    const callback = await relay.handle(new Request(issuer+'/callback?'+new URLSearchParams({
      state:auth.searchParams.get('state'),code:nonce()}),{headers:{cookie}}),'tester');
    const code = new URL(callback.headers.get('location')).searchParams.get('code');
    return post({grant_type:'authorization_code',code,redirect_uri:redirect,code_verifier:verifier});
  }
  return {start,login,calls,post,approvals,widen:()=>{ wrongGrant = true; }};
}

test('Miro read and edit login, refresh and withdrawal never share vendor credentials',async t=>{
  const {calls,login,post} = fixture(t,editor);
  const read = await (await login(reader)).json();
  const edit = await (await login(editor)).json();
  assert.equal(read.scope,'boards:read');
  assert.equal(edit.scope,'boards:read boards:write');
  assert.equal(edit.sub,read.sub);
  assert.ok(edit.expires_in > 0 && edit.expires_in <= 1800);
  assert.equal((await post({...refresh(read.refresh_token),scope:edit.scope})).status,400);
  const nextEdit = await (await post(refresh(edit.refresh_token))).json();
  const nextRead = await (await post(refresh(read.refresh_token))).json();
  assert.equal(nextEdit.scope,edit.scope);
  assert.equal(nextRead.scope,read.scope);
  for (const [index,app] of [reader,editor,editor,reader].entries()) {
    assert.equal(calls[index].form.client_id,app.client);
    assert.equal(calls[index].form.client_secret,app.secret);
  }
  assert.equal(calls[2].form.refresh_token,calls[1].refresh_token);
  assert.equal(calls[3].form.refresh_token,calls[0].refresh_token);
  for (const [grant,app] of [[nextRead,reader],[nextEdit,editor]]) {
    const revoked = await post({token:grant.refresh_token,token_type_hint:'refresh_token'},'/revoke');
    assert.equal(revoked.status,200);
    assert.deepEqual(calls.at(-1).withdraw,{clientId:app.client,clientSecret:app.secret,accessToken:grant.access_token});
  }
});

test('Miro read alone works without editor, denied or revoked editing never falls back',async t=>{
  const only = fixture(t);
  assert.equal((await only.login(reader)).status,200);
  for (const scopes of ['boards:write','boards:read boards:write','boards:read identity:read','boards:read boards:read'])
    assert.equal((await only.start(scopes)).status,400);
  only.widen();
  assert.equal((await only.login(reader)).status,400);
  const both = fixture(t,editor);
  const edit = await (await both.login(editor)).json();
  both.approvals.delete(editor.review);
  assert.equal((await both.post(refresh(edit.refresh_token))).status,400);
  assert.equal((await both.start('boards:write')).status,400);
  assert.equal((await both.start('boards:read boards:write')).status,400);
  assert.equal((await both.login(reader)).status,200);
  assert.equal(both.calls.length,2);
});

test('Miro requires two distinct reviewed clients and Sentry cannot use this issuer',()=>{
  const options = {permits:()=>true};
  assert.throws(()=>createRelay({...reader,id:'sentry',scopes:['event:read']},options));
  assert.throws(()=>createRelay({...reader,scopes:editor.scopes},options));
  for (const changes of [{client:reader.client},{secret:reader.secret},{approved:false},{expires:1},
    {environment:'production'},{review:reader.review},{scopes:['boards:write']},{scopes:['boards:read','identity:read']}]) {
    assert.throws(()=>createRelay({...reader,miroEditor:{...editor,...changes}},options));
  }
});
