import test from 'node:test';
import assert from 'node:assert/strict';
import {createHmac} from 'node:crypto';
import {authorization,checkCallback,digest,exchange,nonce,withdraw} from './products.mjs';

const origins = {
  asana:['app.asana.com','app.asana.com','users:read workspaces:read projects:read tasks:read'],
  polar:['auth.polar.com','auth.polar.com','sleep:read'],
  shopify:['demo.myshopify.com','demo.myshopify.com','read_products'],
  jira:['auth.atlassian.com','auth.atlassian.com','read:jira-work read:me offline_access'],
  confluence:['auth.atlassian.com','auth.atlassian.com','read:page:confluence read:content.metadata:confluence read:space:confluence read:me offline_access'],
  feishu:['accounts.feishu.cn','open.feishu.cn','space:document:retrieve docx:document:readonly docx:document:write_only offline_access'],
  lark:['accounts.larksuite.com','open.larksuite.com','drive:drive:readonly docx:document:readonly docx:document offline_access'],
  miro:['miro.com','api.miro.com','boards:read']
};
for (const [id,[authorize,token,scope]] of Object.entries(origins)) {
  test(id + ' confidential exchange and product isolation', async () => {
    const row = {id, client:'client',secret:nonce(),callback:'https://relay.example/callback',
      shop:'demo.myshopify.com',scopes:scope.split(' ')};
    const grant = {state:nonce(),verifier:nonce(),scopes:row.scopes,code:nonce()};
    const url = new URL(authorization(row,grant));
    assert.equal(url.hostname,authorize);
    assert.equal(url.searchParams.get('state'),grant.state);
    assert.equal(url.href.includes(row.secret),false);
    if (['asana','lark','feishu'].includes(id)) assert.equal(url.searchParams.get('code_challenge'),digest(grant.verifier));
    const data = {access_token:nonce(),expires_in:3600,token_type:'bearer',scope,refresh_token:nonce(),code:0};
    if (id === 'miro') Object.assign(data,{team_id:'120',user_id:'100'});
    if (id === 'shopify') {
      delete data.refresh_token;
      Object.assign(data,{associated_user:{id:172},associated_user_scope:scope});
      assert.equal(url.searchParams.get('grant_options[]'),'per-user');
    }
    if (id === 'asana') delete data.scope;
    const send = async (url,init) => {
      assert.equal(new URL(url).hostname,token);
      assert.equal(new URL(url).search,'');
      assert.equal(init.redirect,'error');
      const body = init.headers['content-type'] === 'application/json' ?
        JSON.parse(init.body) : Object.fromEntries(new URLSearchParams(init.body));
      if (url === 'https://demo.myshopify.com/admin/api/2026-10/graphql.json') {
        assert.equal(init.headers['X-Shopify-Access-Token'],data.access_token);
        return Response.json({data:{shop:{myshopifyDomain:row.shop},
          currentAppInstallation:{accessScopes:[{handle:scope}]}}});
      }
      if (url === 'https://app.asana.com/-/token_info') {
        assert.deepEqual(body,{token:data.access_token});
        return Response.json({active:true,token_type:'bearer',scope,client_id:row.client});
      }
      if (id === 'polar') {
        assert.ok(init.headers.authorization.startsWith('Basic '));
        assert.equal(body.client_secret,undefined);
      } else assert.equal(body.client_secret,row.secret);
      return Response.json(data);
    };
    const first = await exchange(row,grant,send);
    assert.equal(first.access,data.access_token);
    if (id === 'miro') assert.equal(first.subject,'120:100');
    if (id === 'shopify') {
      assert.equal(first.subject,'demo.myshopify.com:172');
      data.associated_user_scope = '';
      await assert.rejects(exchange(row,grant,send));
    } else {
      const next = {...grant,refresh:first.refresh,subject:first.subject};
      data.access_token = nonce();
      if (id === 'asana') delete data.refresh_token;
      else data.refresh_token = nonce();
      const renewed = await exchange(row,next,send);
      assert.equal(renewed.subject,first.subject);
      if (id === 'polar') {
        assert.match(first.subject,/^polar-[\w-]{43}$/);
        assert.notEqual((await exchange(row,grant,send)).subject,first.subject);
      }
      data.scope = 'extra';
      await assert.rejects(exchange(row,next,send));
    }
    await assert.rejects(exchange(row,grant,async () => Response.redirect('https://other.example/')));
    await assert.rejects(exchange(row,grant,async () => Response.json({...data,large:'x'.repeat(65536)})));
    await assert.rejects(exchange(row,grant,async () => { throw new Error('simulated timeout'); }));
  });
}

test('Shopify signature binds every field, time and exact shop', () => {
  const row = {id:'shopify',secret:nonce(),shop:'demo.myshopify.com'};
  const now = Math.trunc(Date.now()/1000);
  const query = {shop:row.shop,state:nonce(),code:nonce(),timestamp:String(now)};
  const text = Object.keys(query).sort().map(k => k+'='+query[k]).join('&');
  query.hmac = createHmac('sha256',row.secret).update(text).digest('hex');
  checkCallback(row,query,now);
  for (const changes of [{shop:'other.myshopify.com'},{code:nonce()},{host:'bad'},{hmac:''}])
    assert.throws(() => checkCallback(row,{...query,...changes},now));
  assert.throws(() => checkCallback(row,query,now+301));
});

test('only documented upstream revocation receipts confirm a withdrawal', async () => {
  const config = {client:nonce(),secret:nonce()};
  const grant = {refresh:nonce(),revokeAccess:nonce()};
  assert.ok(await withdraw({...config,id:'asana'},grant,async (url,{body}) => {
    assert.equal(url,'https://app.asana.com/-/oauth_revoke');
    assert.equal(new URLSearchParams(body).get('token'),grant.refresh);
    return new Response(null,{status:200});
  }));
  assert.ok(await withdraw({...config,id:'miro'},grant,async (url,{body}) => {
    assert.equal(url,'https://api.miro.com/v2/oauth/revoke');
    assert.equal(JSON.parse(body).accessToken,grant.revokeAccess);
    return new Response(null,{status:204});
  }));
  assert.equal(await withdraw({...config,id:'asana'},grant,async () =>
    new Response(null,{status:200,headers:{'content-type':'text/html'}})),false);
  assert.equal(await withdraw({...config,id:'feishu'},grant,async () => assert.fail()),false);
});
