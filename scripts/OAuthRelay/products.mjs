// Confidential service boundary. These are fixed provider protocols, never URLs,
// methods, headers or token fields supplied by a desktop client or component.
import {createHash, createHmac, randomBytes, timingSafeEqual} from 'node:crypto';

export function requireValid(ok) {
  if (!ok) throw new Error('denied');
}
export const nonce = () => randomBytes(32).toString('base64url');
export const digest = value => createHash('sha256').update(value).digest('base64url');
export const opaque = x => typeof x === 'string' && /^[\x21-\x7e]{1,8192}$/.test(x);
export const hubspotResource = 'https://mcp.hubspot.com';
const usesPKCE = id => ['feishu','lark','asana','hubspot'].includes(id);
const lark = id => id === 'feishu' || id === 'lark';
const atlassian = id => id === 'jira' || id === 'confluence';

// Mirror ReviewedRelay in the confidential service. Check both the review
// ceiling and the actual selection. Never repair an incomplete request by
// adding permissions behind the user's back.
export function checkGrantScopes(row,selection) {
  const grants = new Set(selection);
  requireValid(Array.isArray(selection) && selection.length > 0 && grants.size === selection.length &&
    selection.every(scope => row.scopes.includes(scope)));
  function allow(required,optional = []) {
    const allowed = new Set([...required,...optional]);
    requireValid(required.every(scope=>grants.has(scope)) && selection.every(scope=>allowed.has(scope)));
  }
  switch (row.id) {
    case 'feishu':
    case 'lark': {
      const folder = row.id === 'feishu' ? 'space:document:retrieve' : 'drive:drive:readonly';
      const append = row.id === 'feishu' ? 'docx:document:write_only' : 'docx:document';
      allow(['offline_access',folder],['docx:document:readonly',append,'bitable:app:readonly',
        'base:record:create','base:record:update']);
      requireValid(!grants.has(append) || grants.has('docx:document:readonly'));
      requireValid((!grants.has('base:record:create') && !grants.has('base:record:update')) ||
        grants.has('bitable:app:readonly'));
      break;
    }
    case 'asana':
      allow(['users:read','workspaces:read','projects:read','tasks:read'],['tasks:write','stories:read','stories:write']);
      requireValid(!grants.has('stories:write') || grants.has('stories:read'));
      break;
    case 'jira':
      allow(['read:me','offline_access','read:jira-work'],['read:jira-user','write:jira-work']);
      break;
    case 'confluence':
      allow(['read:me','offline_access','read:page:confluence','read:content.metadata:confluence',
        'read:space:confluence'],['read:content-details:confluence','write:page:confluence']);
      break;
    case 'miro': allow(['boards:read'],['boards:write']); break;
    case 'polar': allow([],['sleep:read','training_sessions:read']); break;
    case 'shopify':
      allow([],['read_products','read_inventory','read_locations','read_orders']);
      if (grants.has('read_orders')) {
        requireValid(row.protectedOrdersReviewed === true && row.managedInstallation === true &&
          typeof row.storeHandle === 'string' && /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(row.storeHandle) &&
          row.scopes.includes('read_products') && row.scopes.includes('read_inventory'));
      }
      break;
    case 'hubspot': allow(['read']); break;
    default: throw new Error('unsupported');
  }
}

function endpoints(id, shop) {
  if (atlassian(id)) return ['https://auth.atlassian.com/authorize','https://auth.atlassian.com/oauth/token'];
  if (lark(id)) {
    const region = id === 'feishu' ? 'feishu.cn' : 'larksuite.com';
    return ['https://accounts.'+region+'/open-apis/authen/v1/authorize',
            'https://open.'+region+'/open-apis/authen/v2/oauth/token'];
  }
  switch (id) {
    case 'hubspot': return [hubspotResource+'/oauth/authorize/user',hubspotResource+'/oauth/v3/token'];
    case 'shopify':
      requireValid(typeof shop === 'string' && /^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.myshopify\.com$/.test(shop));
      return ['https://'+shop+'/admin/oauth/authorize','https://'+shop+'/admin/oauth/access_token'];
    case 'polar': return ['https://auth.polar.com/oauth/authorize','https://auth.polar.com/oauth/token'];
    case 'asana': return ['https://app.asana.com/-/oauth_authorize','https://app.asana.com/-/oauth_token'];
    case 'miro': return ['https://miro.com/oauth/authorize','https://api.miro.com/v1/oauth/token'];
    default: throw new Error('unsupported');
  }
}

// This URL is only for a merchant administrator's separate managed-install
// decision. Neither a redirect nor the OAuth 'scope' parameter proves a grant.
export function shopifyOrderRequest(row) {
  requireValid(row.id === 'shopify');
  checkGrantScopes(row,['read_orders']);
  endpoints('shopify',row.shop);
  const url = new URL('https://admin.shopify.com/store/'+row.storeHandle+'/oauth/install');
  url.search = new URLSearchParams({client_id:row.client,optional_scopes:'read_orders'});
  return url.href;
}

export function authorization(row, {scopes, state, verifier}) {
  checkGrantScopes(row,scopes);
  const {id, client, callback, shop} = row;
  const url = new URL(endpoints(id, shop)[0]);
  const params = {client_id:client, redirect_uri:callback, state, response_type:'code', scope:scopes.join(' ')};
  if (atlassian(id)) Object.assign(params, {audience:'api.atlassian.com', prompt:'consent'});
  if (usesPKCE(id)) Object.assign(params, {code_challenge:digest(verifier), code_challenge_method:'S256'});
  if (id === 'hubspot') {
    // The custom connector's permissions are decided during installation.
    // Desktop 'read' is a host policy, never an upstream OAuth scope.
    params.resource = hubspotResource;
    delete params.scope;
  }
  if (id === 'shopify') {
    delete params.response_type;
    params.scope = scopes.join(',');
    params['grant_options[]'] = 'per-user';
  }
  if (id === 'miro') {
    // Miro grants the complete registration. Never request a subset and
    // present the broader credential as a narrowly scoped result.
    requireValid(scopes.length === row.scopes.length);
    delete params.scope;
  }
  url.search = new URLSearchParams(params);
  return url.href;
}

export function checkCallback(row, query, now) {
  requireValid(!Object.hasOwn(query,'error') && opaque(query.code));
  if (row.id === 'hubspot' && Object.hasOwn(query,'iss')) requireValid(query.iss === hubspotResource);
  if (row.id !== 'shopify') return;
  const {hmac, ...fields} = query;
  requireValid(fields.shop === row.shop && /^[0-9]{10}$/.test(fields.timestamp) &&
    Math.abs(Number(fields.timestamp) - now) <= 300 && /^[a-f0-9]{64}$/.test(hmac));
  const canonical = Object.keys(fields).sort().map(key => {
    requireValid(/^[A-Za-z0-9_]+$/.test(key) && !/[&\r\n]/.test(fields[key]));
    return key+'='+fields[key];
  }).join('&');
  const value = createHmac('sha256',row.secret).update(canonical).digest();
  requireValid(timingSafeEqual(value,Buffer.from(hmac,'hex')));
}

export async function readBounded(message, maxBytes) {
  const reader = message.body?.getReader();
  requireValid(reader && Number(message.headers.get('content-length') ?? '0') <= maxBytes);
  const parts = [];
  let count = 0;
  try {
    while (true) {
      const {done,value} = await reader.read();
      if (done) break;
      count += value.byteLength;
      requireValid(count <= maxBytes);
      parts.push(value);
    }
  } finally { await reader.cancel(); }
  return new TextDecoder('utf-8',{fatal:true}).decode(Buffer.concat(parts));
}

function checkScopes(scope, expected, delimiter = ' ') {
  const parts = typeof scope === 'string' ? scope.split(delimiter) : [];
  requireValid(parts.length === expected.length && expected.every(item => parts.includes(item)));
}

async function postJSON(send,url,headers,body) {
  const reply = await send(url,{method:'POST',headers,body,redirect:'error',cache:'no-store',
    credentials:'omit',signal:AbortSignal.timeout(url.startsWith(hubspotResource+'/') ? 4500 : 6000)});
  return responseJSON(reply);
}

async function responseJSON(reply) {
  requireValid(reply.status === 200 && !reply.redirected &&
    /^application\/json(?:\s*;\s*charset="?utf-8"?)?$/i.test(reply.headers.get('content-type')));
  const data = JSON.parse(await readBounded(reply,65536));
  requireValid(data && !Object.hasOwn(data,'error'));
  return data;
}

export async function withdraw(row,grant,send) {
  let url,body,type,status;
  if (row.id === 'asana' && opaque(grant.refresh)) {
    url = 'https://app.asana.com/-/oauth_revoke';
    body = new URLSearchParams({client_id:row.client,client_secret:row.secret,token:grant.refresh}).toString();
    type = 'application/x-www-form-urlencoded';
    status = 200;
  } else if (row.id === 'miro' && opaque(grant.revokeAccess)) {
    url = 'https://api.miro.com/v2/oauth/revoke';
    body = JSON.stringify({clientId:row.client,clientSecret:row.secret,accessToken:grant.revokeAccess});
    type = 'application/json';
    status = 204;
  } else return false;
  const result = await send(url,{method:'POST',body,headers:{'content-type':type},redirect:'error',
    credentials:'omit',cache:'no-store',signal:AbortSignal.timeout(6000)});
  await result.body?.cancel();
  return result.status === status && !result.redirected &&
    !/^text\/html/i.test(result.headers.get('content-type') ?? '');
}

// A per-user token can be narrower than the installation. Do not label
// an overbroad bearer as a smaller user grant or return any installation data.
async function confirmShopify(row,scopes,data,send) {
  requireValid(typeof data.scope === 'string' && !Object.hasOwn(data,'refresh_token') &&
    Number.isSafeInteger(data.associated_user?.id) && data.associated_user.id > 0);
  const installation = data.scope.split(',');
  checkGrantScopes(row,installation);
  checkScopes(data.associated_user_scope,scopes,',');
  requireValid(scopes.every(s => installation.includes(s)));
  if (row.managedInstallation === true) {
    requireValid(installation.includes('read_products') && installation.includes('read_inventory'));
  }
  const url = 'https://'+row.shop+'/admin/api/2026-10/graphql.json';
  const headers = {accept:'application/json','content-type':'application/json','X-Shopify-Access-Token':data.access_token};
  const query = 'query RelayInstallation { shop { myshopifyDomain } currentAppInstallation { accessScopes { handle } } }';
  const reply = await postJSON(send,url,headers,JSON.stringify({query}));
  const granted = reply.data?.currentAppInstallation?.accessScopes;
  requireValid(!Object.hasOwn(reply,'errors') && reply.data?.shop?.myshopifyDomain === row.shop &&
    Array.isArray(granted) && granted.length === installation.length);
  const handles = granted.map(scope => scope?.handle);
  requireValid(installation.every(scope => handles.includes(scope)));
}

export async function exchange(row, grant, send) {
  const {id,client,secret,callback,shop} = row;
  const {scopes,code,verifier,refresh} = grant;
  checkGrantScopes(row,scopes);
  const url = endpoints(id, shop)[1];
  const headers = {accept:'application/json','content-type':'application/x-www-form-urlencoded'};
  const params = refresh ? {grant_type:'refresh_token',refresh_token:refresh} :
    {grant_type:'authorization_code',code,redirect_uri:callback};
  if (id === 'polar') {
    headers.authorization = 'Basic '+Buffer.from(client+':'+secret).toString('base64');
  } else {
    params.client_id = client;
    params.client_secret = secret;
  }
  if (!refresh && usesPKCE(id)) params.code_verifier = verifier;
  if (id === 'hubspot') params.resource = hubspotResource;
  if (id === 'shopify') {
    requireValid(!refresh);
    delete params.redirect_uri;
    delete params.grant_type;
  }
  let body;
  if (lark(id) || atlassian(id) || id === 'shopify') {
    headers['content-type'] = 'application/json';
    body = JSON.stringify(params);
  } else body = new URLSearchParams(params).toString();
  const data = await postJSON(send,url,headers,body);
  requireValid(opaque(data.access_token) &&
    Number.isSafeInteger(data.expires_in) && data.expires_in > 0 && data.expires_in <= 86400);
  if (id === 'hubspot') return hubspotGrant(row,grant,data,send,headers,url);
  let subject;
  if (id === 'shopify') {
    await confirmShopify(row,scopes,data,send);
    subject = shop+':'+data.associated_user.id;
  } else {
    requireValid(/^bearer$/i.test(data.token_type));
    if (id === 'asana' && data.scope === undefined) {
      const info = await postJSON(send,'https://app.asana.com/-/token_info',headers,
        new URLSearchParams({token:data.access_token}).toString());
      requireValid(info.active === true && info.client_id === client && info.token_type === 'bearer');
      checkScopes(info.scope,scopes);
    } else {
      // Some providers only include API permissions in this field.
      const expected = (atlassian(id) || lark(id)) && !data.scope?.split(' ').includes('offline_access')
        ? scopes.filter(x => x !== 'offline_access') : scopes;
      checkScopes(data.scope,expected);
    }
    if (lark(id)) requireValid(data.code === 0);
    if (id === 'miro') {
      const valid = x => typeof x === 'string' && /^[1-9][0-9]{0,23}$/.test(x);
      requireValid(valid(data.team_id) && valid(data.user_id));
      subject = data.team_id+':'+data.user_id;
    }
    if (id === 'polar') subject = grant.subject ?? 'polar-'+nonce();
    const next = id === 'asana' && data.refresh_token === undefined ? refresh : data.refresh_token;
    requireValid(opaque(next) && next !== data.access_token && data.access_token !== refresh);
    if (atlassian(id) || lark(id) || id === 'miro') requireValid(next !== refresh);
    return {access:data.access_token,refresh:next,lifetime:data.expires_in,subject};
  }
  return {access:data.access_token,lifetime:data.expires_in,subject};
}


// This allowlist is deliberately narrower than the MCP server. In particular,
// a new tool, an email body, a sensitive property or a write scope requires
// review. The per-release set is narrower still and may not grow on refresh.
const hubspotRead = new Set(['oauth','crm.objects.deals.read','crm.objects.contacts.read',
  'crm.objects.owners.read','crm.schemas.deals.read','crm.schemas.contacts.read',
  'crm.objects.tasks.read','crm.objects.meetings.read','crm.objects.calls.read',
  'crm.objects.notes.read','crm.objects.emails.read']);
function decimal(value) {
  requireValid((Number.isSafeInteger(value) || typeof value === 'string') && /^[1-9][0-9]{0,18}$/.test(value));
  return String(value);
}

// Discovery is an assertion, not a source of destinations. In particular,
// never follow a discovered alternate host with a credential.
export async function verifyHubspotServer(send) {
  async function metadata(name) {
    return responseJSON(await send(hubspotResource+'/.well-known/'+name,{
      method:'GET',headers:{accept:'application/json'},redirect:'error',cache:'no-store',
      credentials:'omit',signal:AbortSignal.timeout(2500)
    }));
  }
  const [resource,server] = await Promise.all([
    metadata('oauth-protected-resource'),metadata('oauth-authorization-server')
  ]);
  const only = (list,value) => Array.isArray(list) && list.length === 1 && list[0] === value;
  const has = (list,value) => Array.isArray(list) && list.includes(value);
  const empty = list => Array.isArray(list) && list.length === 0;
  const [authorize,token] = endpoints('hubspot');
  requireValid(resource.resource === hubspotResource && only(resource.authorization_servers,hubspotResource) &&
    empty(resource.scopes_supported) && server.issuer === hubspotResource && empty(server.scopes_supported) &&
    server.authorization_endpoint === authorize && server.token_endpoint === token &&
    server.introspection_endpoint === token+'/introspect' &&
    only(server.token_endpoint_auth_methods_supported,'client_secret_post') &&
    only(server.introspection_endpoint_auth_methods_supported,'client_secret_post') &&
    has(server.introspection_endpoint_token_types_supported,'access_token') &&
    has(server.response_modes_supported,'query') && has(server.response_types_supported,'code') &&
    has(server.grant_types_supported,'authorization_code') && has(server.grant_types_supported,'refresh_token') &&
    only(server.code_challenge_methods_supported,'S256'));
}

export function hubspotReview(config) {
  const {upstreamScopes,appID,scopes} = config;
  requireValid(new URL(config.origin).hostname !== 'hubspot.com' && !new URL(config.origin).hostname.endsWith('.hubspot.com') &&
    scopes.length === 1 && scopes[0] === 'read' &&
    Array.isArray(upstreamScopes) && upstreamScopes.includes('crm.objects.deals.read') &&
    upstreamScopes.length === new Set(upstreamScopes).size && upstreamScopes.every(s=>hubspotRead.has(s)));
  return {appID:decimal(appID),upstreamScopes:Object.freeze([...upstreamScopes])};
}

function hubspotClaims(data,row,required) {
  if (data.iss !== undefined) requireValid(data.iss === hubspotResource);
  if (data.client_id !== undefined) requireValid(data.client_id === row.client);
  if (data.app_id !== undefined) requireValid(decimal(data.app_id) === row.appID);
  // Require a positive MCP audience assertion, never infer it from the
  // destination alone or accept an unrelated REST API grant.
  if (required) requireValid(data.aud !== undefined || data.resource !== undefined);
  if (data.aud !== undefined) requireValid(data.aud === hubspotResource ||
    (Array.isArray(data.aud) && data.aud.length === 1 && data.aud[0] === hubspotResource));
  if (data.resource !== undefined) requireValid(data.resource === hubspotResource);
  if (required || data.scopes !== undefined) {
    requireValid(Array.isArray(data.scopes) && data.scopes.length === row.upstreamScopes.length &&
      row.upstreamScopes.every(scope=>data.scopes.includes(scope)));
  }
  if (data.scope !== undefined) checkScopes(data.scope,row.upstreamScopes);
}

async function hubspotGrant(row,grant,data,send,headers,url) {
  requireValid(/^bearer$/i.test(data.token_type) && opaque(data.refresh_token) &&
    data.refresh_token !== data.access_token && data.access_token !== grant.refresh);
  hubspotClaims(data,row,false);
  const body = new URLSearchParams({client_id:row.client,client_secret:row.secret,
    token_type_hint:'access_token',access_token:data.access_token}).toString();
  const info = await postJSON(send,url+'/introspect',headers,body);
  requireValid(info.active === true && info.token === data.access_token &&
    info.client_id === row.client && decimal(info.app_id) === row.appID &&
    info.token_use === 'access_token' && /^bearer$/i.test(info.token_type) &&
    Number.isSafeInteger(info.expires_in) && info.expires_in > 0 && info.expires_in <= 86400);
  hubspotClaims(info,row,true);
  const portal = decimal(info.hub_id), user = decimal(info.user_id);
  if (data.hub_id !== undefined) requireValid(decimal(data.hub_id) === portal);
  if (data.user_id !== undefined) requireValid(decimal(data.user_id) === user);
  if (info.signed_access_token !== undefined) {
    // The introspection endpoint is authoritative. Do not parse bearer tokens
    // or try to verify proprietary signatures locally.
    const signed = info.signed_access_token;
    requireValid(signed?.isUserLevel === true && decimal(signed.hubId) === portal &&
      decimal(signed.userId) === user && decimal(signed.appId) === row.appID);
  }
  return {access:data.access_token,refresh:data.refresh_token,subject:portal+':'+user,
    lifetime:Math.min(data.expires_in,info.expires_in)};
}
