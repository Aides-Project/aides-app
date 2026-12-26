// Single-process Fetch handler for a separately reviewed HTTPS service.
// No listener, defaults, package loader, user-defined destinations or disk vault.
import {authorization, checkCallback, digest, exchange, withdraw, hubspotResource, hubspotReview, verifyHubspotServer, nonce, opaque, readBounded, requireValid} from './products.mjs';

const common = {'cache-control':'no-store','referrer-policy':'no-referrer',
  'content-security-policy':"default-src 'none'; frame-ancestors 'none'",'x-content-type-options':'nosniff'};
const json = (data,status=200) => Response.json(data,{status,headers:common});
const deny = () => json({error:'invalid_grant'},400);
const now = () => Math.floor(Date.now()/1000);
const isNonce = value => typeof value === 'string' && /^[\w-]{43}$/.test(value);
const isPKCE = value => typeof value === 'string' && /^[\w-]{64}$/.test(value);
const redirect = (location,cookie) => new Response(null,{status:303,headers:{
  ...common,location,'set-cookie':cookie+'; Path=/; HttpOnly; Secure; SameSite=Lax'
}});
function fields(params) {
  const result = Object.create(null);
  for (const [key,value] of params) {
    requireValid(!Object.hasOwn(result,key) && /^[a-z_]+$/.test(key) && value.length <= 8192);
    result[key] = value;
  }
  return result;
}
function exact(params, allowed) {
  requireValid(Object.keys(params).length === allowed.length && allowed.every(key => params[key]));
}
function loopback(uri,id) {
  const port = Number(new URL(uri).port);
  return port >= 1024 && port <= 65535 && uri === 'http://127.0.0.1:'+port+'/oauth/'+id;
}

// Miro assigns the full app scope set at installation. The default
// registration is always read-only. A separately reviewed editor can be
// added under the same public PKCE issuer without broadening that grant.
function miroRegistrations(row) {
  requireValid(row.scopes.length === 1 && row.scopes[0] === 'boards:read');
  const edit = row.miroEditor;
  let editor;
  if (edit !== undefined) {
    requireValid(edit?.approved === true && edit.environment === row.environment &&
      Number.isSafeInteger(edit.review) && edit.review > 0 && edit.review !== row.review &&
      Number.isSafeInteger(edit.expires) && edit.expires > now() &&
      opaque(edit.client) && opaque(edit.secret) &&
      new Set([row.clientID,row.client,row.secret,edit.client,edit.secret]).size === 5 &&
      Array.isArray(edit.scopes) && edit.scopes.length === 2 &&
      edit.scopes.includes('boards:read') && edit.scopes.includes('boards:write'));
    editor = Object.freeze({id:row.id,callback:row.callback,client:edit.client,secret:edit.secret,
      scopes:Object.freeze([...edit.scopes]),review:edit.review,expires:Math.min(row.expires,edit.expires)});
  }
  return selected => {
    requireValid(selected.includes('boards:read'));
    if (selected.length === 1) return row;
    requireValid(editor && selected.length === 2 && selected.includes('boards:write'));
    return editor;
  };
}

// One row per issuer, environment and public client.
// An authenticated server-side admission must independently authorize this
// browser principal for this exact distribution. Never accept request claims.
export function createRelay(config, {permits, send=fetch}) {
  const {origin,environment,id,review,clientID,client,secret,expires,approved,scopes} = config;
  requireValid(typeof permits === 'function' && approved === true &&
    ['testing','production'].includes(environment) && Number.isSafeInteger(review) && review > 0 &&
    Number.isSafeInteger(expires) && expires > now() && opaque(client) && opaque(secret) &&
    typeof clientID === 'string' && /^[\w-]{8,128}$/.test(clientID) && client !== clientID && client !== secret && secret !== clientID &&
    /^https:\/\/[a-z0-9.-]+\.[a-z]{2,}$/.test(origin) && new URL(origin).origin === origin &&
    ['asana','jira','confluence','feishu','lark','polar','miro','shopify','hubspot'].includes(id) &&
    scopes.length > 0 && scopes.length <= 64 && new Set(scopes).size === scopes.length &&
    scopes.every(s => typeof s === 'string' && /^[A-Za-z0-9_.:-]{1,128}$/.test(s)));
  if (id === 'shopify') {
    requireValid(scopes.every(s => ['read_products','read_inventory','read_locations'].includes(s) ||
      (s === 'read_orders' && config.protectedOrdersReviewed === true)));
  }
  if (id === 'polar') requireValid(scopes.every(s => ['sleep:read','training_sessions:read'].includes(s)));
  const issuer = [origin,'oauth','v1',environment,id,review].join('/');
  const mcp = id === 'hubspot';
  const extra = mcp ? hubspotReview(config) : {};
  const row = Object.freeze({...config,...extra,scopes:Object.freeze([...scopes]),callback:issuer+'/callback'});
  const registration = id === 'miro' ? miroRegistrations(row) : () => row;
  const mandatory = ['jira','confluence'].includes(id) ? ['read:me','offline_access'] :
    ['lark','feishu'].includes(id) ? ['offline_access'] : [];
  const tickets = new Map();
  function purge() {
    for (const [key,item] of tickets) if (item.deadline <= now()) tickets.delete(key);
  }
  // Expired secrets are dropped even if the relay goes idle.
  const timer = setInterval(purge,15000);
  timer.unref();
  let closed = false;
  function put(kind,record,seconds) {
    requireValid(!closed && tickets.size < 1000 && expires > now());
    const key = nonce();
    tickets.set(digest(key),{...record,kind,deadline:Math.min(expires,now()+seconds)});
    return key;
  }
  function consume(key,kind) {
    requireValid(isNonce(key));
    const index = digest(key);
    const saved = tickets.get(index);
    requireValid(saved?.kind === kind && saved.deadline > now());
    tickets.delete(index); // atomic in this isolate, including across awaits
    return saved;
  }
  function grantFields(input,names) {
    if (mcp) requireValid(input.resource === hubspotResource);
    exact(input,mcp ? [...names,'resource'] : names);
  }
  async function admit(principal,selected,subject) {
    const app = registration(selected);
    const context = mcp ? {resource:hubspotResource,subject,upstreamScopes:row.upstreamScopes} :
      id === 'miro' ? {upstreamReview:app.review} : {};
    requireValid(!closed && opaque(principal) && app.expires > now() &&
      await permits({...context,principal,issuer,clientID,scopes:[...selected]}) === true &&
      !closed && app.expires > now());
  }
  async function authorize(query,principal) {
    grantFields(query,['client_id','response_type','redirect_uri','state','scope','code_challenge','code_challenge_method']);
    const selected = query.scope.split(' ');
    const app = registration(selected);
    requireValid(query.client_id === clientID && query.response_type === 'code' &&
      loopback(query.redirect_uri,id) && isPKCE(query.state) && isNonce(query.code_challenge) &&
      query.code_challenge_method === 'S256' && selected.length === new Set(selected).size &&
      selected.every(s => app.scopes.includes(s)) && mandatory.every(s => selected.includes(s)) &&
      selected.some(s => !mandatory.includes(s)));
    await admit(principal,selected);
    if (mcp) await verifyHubspotServer(send);
    const browser = nonce(), verifier = nonce();
    const state = put('state',{principal,scopes:selected,browser:digest(browser),verifier,query},300);
    return redirect(authorization(app,{scopes:selected,state,verifier}),
      '__Host-relay-'+state+'='+browser+'; Max-Age=300');
  }
  async function callback(query,request,principal) {
    const saved = consume(query.state,'state');
    const cookie = '__Host-relay-'+query.state+'=';
    const bindings = (request.headers.get('cookie') ?? '').split(/;\s*/).filter(x => x.startsWith(cookie));
    requireValid(bindings.length === 1 && digest(bindings[0].slice(cookie.length)) === saved.browser &&
      principal === saved.principal);
    await admit(principal,saved.scopes);
    const target = new URL(saved.query.redirect_uri);
    target.searchParams.set('state',saved.query.state);
    target.searchParams.set('iss',issuer);
    if (Object.hasOwn(query,'error') && !Object.hasOwn(query,'code')) {
      target.searchParams.set('error','access_denied');
    } else {
      checkCallback(registration(saved.scopes),query,now());
      const code = put('code',{principal,scopes:saved.scopes,verifier:saved.verifier,
        code:query.code,challenge:saved.query.code_challenge,redirect:saved.query.redirect_uri},60);
      target.searchParams.set('code',code);
    }
    return redirect(target.href,cookie+'; Max-Age=0');
  }
  async function token(input) {
    let grant;
    if (input.grant_type === 'authorization_code') {
      grantFields(input,['grant_type','client_id','code','redirect_uri','code_verifier']);
      grant = consume(input.code,'code');
      requireValid(grant.redirect === input.redirect_uri && isPKCE(input.code_verifier) &&
        grant.challenge === digest(input.code_verifier));
    } else {
      grantFields(input,['grant_type','client_id','refresh_token']);
      requireValid(input.grant_type === 'refresh_token' && id !== 'shopify');
      grant = consume(input.refresh_token,'refresh');
    }
    const {principal,scopes} = grant;
    await admit(principal,scopes,grant.subject);
    if (mcp) {
      await verifyHubspotServer(send);
      await admit(principal,scopes,grant.subject);
    }
    const start = now();
    const app = registration(scopes);
    const result = await exchange(app,grant,send);
    requireValid(!grant.subject || grant.subject === result.subject);
    await admit(principal,scopes,result.subject);
    const lifetime = Math.min(app.expires,start+result.lifetime)-now();
    requireValid(lifetime > 0);
    let refresh;
    if (result.refresh) refresh = put('refresh',{principal,scopes,refresh:result.refresh,subject:result.subject,
      revokeAccess:id === 'miro' ? result.access : undefined},Math.min(86400*30,app.expires-now()));
    return json({iss:issuer,aud:mcp ? hubspotResource : clientID,token_type:'Bearer',access_token:result.access,
      refresh_token:refresh,expires_in:lifetime,scope:scopes.join(' '),sub:result.subject});
  }
  return {
    close() { closed = true; clearInterval(timer); tickets.clear(); },
    async handle(request,principal) {
      try {
        purge();
        const url = new URL(request.url);
        requireValid(!closed && request.url.length <= 16384 && !url.username && !url.password && !url.hash);
        const route = url.origin+url.pathname;
        if (request.method === 'GET') {
          const query = fields(url.searchParams);
          if (route === issuer+'/authorize') return await authorize(query,principal);
          if (route === row.callback) return await callback(query,request,principal);
        }
        requireValid(request.method === 'POST' && !url.search &&
          request.headers.get('content-type') === 'application/x-www-form-urlencoded');
        const input = fields(new URLSearchParams(await readBounded(request,16384)));
        requireValid(input.client_id === clientID);
        if (route === issuer+'/token') return await token(input);
        if (route === issuer+'/revoke') {
          exact(input,['client_id','token_type_hint','token']);
          requireValid(input.token_type_hint === 'refresh_token');
          const grant = consume(input.token,'refresh');
          if (await withdraw(registration(grant.scopes),grant,send)) return json({success:true});
          // The relay grant is gone. Never claim upstream withdrawal without a
          // provider receipt. OAuthProvider will report "unconfirmed".
          return json({error:'upstream_revocation_unconfirmed'},501);
        }
        return deny();
      } catch { return deny(); }
    }
  };
}
