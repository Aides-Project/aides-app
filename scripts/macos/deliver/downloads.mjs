import { createHmac } from 'node:crypto'
import { setTimeout as delay } from 'node:timers/promises'
import { base, maxDMG, requireValid, sha } from './artifacts.mjs'

export async function read(response,max) {
  requireValid(response.body && Number(response.headers.get('Content-Length') || 0) <= max,'Missing or oversized body')
  let total=0
  const chunks=[]
  for await (const part of response.body) {
    requireValid((total+=part.length)<=max,'Response exceeded the expected size')
    chunks.push(part)
  }
  return Buffer.concat(chunks)
}
const mutable = path => path==='latest.json'||path==='appcast.xml'
const media = path => path.endsWith('.json') ? 'application/json' : path.endsWith('.dmg') ? 'application/x-apple-diskimage'
  : path.endsWith('.xml') ? 'application/xml' : 'text/plain'
const hmac = (key,message) => createHmac('sha256',key).update(message).digest()
function objectPath(path) {
  requireValid(mutable(path)||/^\d+\.\d+\.\d+\/(?:Aides-\d+\.\d+\.\d+-arm64\.dmg|SHA256SUMS\.txt|release\.json)$/.test(path),'Unexpected object key')
  return '/aides-downloads/macos/'+path
}

// Cloudflare R2 S3-compatible SigV4, scoped to GET and conditional PUT.
// No object listing, delete, redirects or caller-provided endpoints.
export function downloads(env,request=fetch,pause=delay) {
  const {CLOUDFLARE_ACCOUNT_ID:account,R2_ACCESS_KEY_ID:access,R2_SECRET_ACCESS_KEY:secret,
    CLOUDFLARE_ZONE_ID:zone,CACHE_PURGE_TOKEN:purge}=env
  requireValid(/^[0-9a-f]{32}$/.test(account) && access && secret,'Missing R2 configuration')
  const host=account+'.r2.cloudflarestorage.com'
  async function origin(path,bytes,previous) {
    const uri=objectPath(path), method=bytes?'PUT':'GET'
    const date=new Date().toISOString().replace(/[:-]|\.\d{3}/g,''),day=date.slice(0,8)
    const digest=sha(bytes??'')
    const headers={host,'x-amz-date':date,'x-amz-content-sha256':digest}
    if (bytes) {
      headers['content-type']=media(path)
      headers['cache-control']=mutable(path)?'public, max-age=60, must-revalidate':'public, max-age=31536000, immutable'
      if (previous!==undefined) {
        requireValid(mutable(path) && /^"[a-f0-9]+"$/.test(previous),'Invalid replacement condition')
        headers['if-match']=previous
      } else headers['if-none-match']='*'
    }
    const names=Object.keys(headers).sort(),signed=names.join(';')
    const canonical=[method,uri,'',names.map(n=>n+':'+headers[n]+'\n').join(''),signed,digest].join('\n')
    const scope=day+'/auto/s3/aws4_request',scheme='AWS4-HMAC-SHA256'
    const key=hmac(hmac(hmac(hmac('AWS4'+secret,day),'auto'),'s3'),'aws4_request')
    const signature=hmac(key,[scheme,date,scope,sha(canonical)].join('\n')).toString('hex')
    headers.authorization=scheme+' Credential='+access+'/'+scope+', SignedHeaders='+signed+', Signature='+signature
    return request('https://'+host+uri,{method,headers,body:bytes,redirect:'error',signal:AbortSignal.timeout(300000)})
  }
  async function refresh(path) {
    if (!purge) return
    requireValid(/^[a-f0-9]{32}$/.test(zone),'Missing Cloudflare zone')
    const response=await request('https://api.cloudflare.com/client/v4/zones/'+zone+'/purge_cache',{
      method:'POST',redirect:'error',signal:AbortSignal.timeout(30000),
      headers:{Authorization:'Bearer '+purge,'Content-Type':'application/json'},body:JSON.stringify({files:[base+path]})
    })
    requireValid(response.ok && (await response.json()).success===true,'Targeted cache refresh failed')
  }
  async function range(path,expected) {
    const start=Math.floor(expected.length/2)
    const r=await request(base+path,{headers:{Range:'bytes='+start+'-','Accept-Encoding':'identity'},redirect:'error',signal:AbortSignal.timeout(300000)})
    requireValid(r.status===206 && r.headers.get('Content-Range')==='bytes '+start+'-'+(expected.length-1)+'/'+expected.length
      && (await read(r,expected.length-start)).equals(expected.subarray(start)),'DMG resume check failed')
  }
  return {
    async get(path) {
      const r=await origin(path)
      if (r.status===404) {
        requireValid((await read(r,8192)).toString().includes('<Code>NoSuchKey</Code>'),'Unrecognized R2 lookup failure')
        return
      }
      const etag=r.headers.get('etag')
      requireValid(r.status===200 && etag,'R2 read failed ('+r.status+')')
      return {etag,bytes:await read(r,path.endsWith('.dmg')?maxDMG:1024*1024)}
    },
    async put(path,bytes,previous) {
      const r=await origin(path,bytes,previous)
      await r.body?.cancel()
      requireValid(r.status===200,'R2 conditional write failed for '+path+' ('+r.status+'). Inspect origin before retrying.')
      await refresh(path)
    },
    async confirm(path,expected) {
      objectPath(path)
      for (const seconds of [0,5,15,45,60,60,60,60]) {
        if (seconds) await pause(seconds*1000)
        const r=await request(base+path,{headers:{'Accept-Encoding':'identity'},redirect:'error',signal:AbortSignal.timeout(300000)})
        if (r.status===404) { await r.body?.cancel(); continue }
        requireValid(r.status===200 && r.headers.get('Content-Type')?.split(';')[0]===media(path),'Invalid public response for '+path)
        const bytes=await read(r,mutable(path)?1024*1024:expected.length)
        if (!bytes.equals(expected)) {
          requireValid(mutable(path),'Immutable public file conflict at '+path)
          continue
        }
        requireValid(Number(r.headers.get('Content-Length'))===bytes.length,'Public content length mismatch for '+path)
        if (path.endsWith('.dmg')) await range(path,expected)
        return
      }
      throw new Error('Public read-back failed for '+path)
    },
    notes: url => checkNotes(url,request)
  }
}

// No credentials or redirects. A generic success page can link to the new
// version in its footer while still showing the previous release's content.
export async function checkNotes(url,request=fetch) {
  requireValid(/^https:\/\/aides\.dev\/changelog\/\d+\.\d+\.\d+$/.test(url),'Unexpected notes path')
  const version=url.split('/').at(-1)
  for (const [language,link] of [['en',url],['zh-Hans',url.replace('/changelog/','/zh/changelog/')]]) {
    const r=await request(link,{redirect:'error',signal:AbortSignal.timeout(30000)})
    const reason='Publish matching '+language+' release notes before the DMG'
    requireValid(r.status===200 && r.headers.get('Content-Type')?.split(';')[0]==='text/html',reason)
    const html=(await read(r,2*1024*1024)).toString('utf8')
    const title=html.match(/<title>([^<]+)<\/title>/)?.[1]??''
    requireValid(html.includes('<html lang="'+language+'"') &&
      html.includes('<link rel="canonical" href="'+link+'"') &&
      title.split(/[^\d.]+/).includes(version),reason)
  }
}
