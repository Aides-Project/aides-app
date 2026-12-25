import { setTimeout as delay } from 'node:timers/promises'
import { base, oldBase, feed, verifyDMG, repository, version, sha, requireValid, publicKey } from './artifacts.mjs'
import { read } from './downloads.mjs'

const releases='https://api.github.com/repos/'+repository+'/releases'
const uploads='https://uploads.github.com/repos/'+repository+'/releases'
const downloadHosts=new Set(['github.com','release-assets.githubusercontent.com','objects.githubusercontent.com'])
const validID=id=>Number.isSafeInteger(id)&&id>0
function asset(release,name) {
  const found=release.assets.filter(a=>a.name===name)
  requireValid(found.length===1 && found[0].state==='uploaded' && found[0].size>0 && validID(found[0].id),'Expected uploaded GitHub asset '+name)
  return found[0]
}
function compatibility(release) {
  requireValid(validID(release.id) && release.draft===false && release.prerelease===false && Array.isArray(release.assets),
    'Expected a public stable GitHub release')
  const v=version(release.tag_name)
  const dmg=asset(release,'Aides-'+v+'-arm64.dmg')
  asset(release,'appcast.xml')
  asset(release,'SHA256SUMS.txt')
  return dmg
}

export function github(token,request=fetch,pause=delay,key=publicKey) {
  requireValid(token,'Missing release credentials')
  // Never attach credentials to a redirect or reuse an upload URL from a response.
  async function api(url,method='GET',data) {
    requireValid(url.startsWith(releases)||url.startsWith(uploads),'Unexpected GitHub endpoint')
    const headers={Authorization:'Bearer '+token,Accept:'application/vnd.github+json'}
    if (data) headers['Content-Type']=Buffer.isBuffer(data)?'application/octet-stream':'application/json'
    const r=await request(url,{method,redirect:'error',signal:AbortSignal.timeout(300000),headers,
      body:Buffer.isBuffer(data)?data:data?JSON.stringify(data):undefined})
    requireValid(r.status===(method==='POST'?201:200),'GitHub '+method+' failed ('+r.status+')')
    return JSON.parse((await read(r,10*1024*1024)).toString('utf8'))
  }
  async function bytes(url,maximum,privateAsset=false) {
    for (let i=0;i<5;++i) {
      const target=new URL(url)
      const authenticated=privateAsset && i===0
      requireValid(target.protocol==='https:' && !target.username && !target.password && !target.port
        && (authenticated ? url.startsWith(releases+'/assets/') : downloadHosts.has(target.hostname)),'Unexpected asset destination')
      const headers=authenticated?{Authorization:'Bearer '+token,Accept:'application/octet-stream'}:{}
      const r=await request(url,{headers,redirect:'manual',signal:AbortSignal.timeout(300000)})
      if ([301,302,303,307,308].includes(r.status)) {
        await r.body?.cancel()
        const location=r.headers.get('location')
        requireValid(location,'Missing asset location')
        url=new URL(location,url).href
        continue
      }
      requireValid(r.status===200,'GitHub download failed ('+r.status+')')
      return read(r,maximum)
    }
    throw new Error('Too many GitHub download redirects')
  }
  async function latest(githubOnly=false) {
    // Use the workflow token for the API quota. Asset downloads remain anonymous.
    const release=await api(releases+'/latest')
    const dmg=compatibility(release), tag=release.tag_name
    const get=name=>bytes(oldBase+'latest/download/'+name,asset(release,name).size)
    const xml=await get('appcast.xml'), info=feed(xml,key)
    const bridge=info.url===base+info.version+'/'+dmg.name && info.notes==='https://aides.dev/changelog/'+info.version
    requireValid(!githubOnly || !bridge,'Expected GitHub-only updates')
    requireValid(info.version===version(tag) && info.size===dmg.size &&
      (bridge || (info.url===oldBase+'download/'+tag+'/'+dmg.name && info.notes===oldBase+'tag/'+tag)),'GitHub latest and Sparkle disagree')
    const image=await get(dmg.name), digest=sha(image), sum=await get('SHA256SUMS.txt')
    verifyDMG(info,image,key)
    requireValid(sum.toString()===digest+'  '+dmg.name+'\n','Legacy GitHub checksum failed')
    if (bridge) {
      const direct=await request(info.url,{redirect:'error',signal:AbortSignal.timeout(300000)})
      requireValid(direct.status===200 && (await read(direct,image.length)).equals(image),'Legacy Sparkle enclosure is unavailable')
    }
    return {id:release.id,tag,version:info.version,build:info.build,bridge,digest,xml}
  }
  async function drafts(bundle) {
    const matches=[]
    for (let page=1; page<=20; ++page) {
      const rows=await api(releases+'?per_page=100&page='+page)
      requireValid(Array.isArray(rows),'Invalid release listing')
      matches.push(...rows.filter(r=>r.tag_name===bundle.m.version || r.tag_name==='v'+bundle.m.version))
      if (rows.length<100) return matches
    }
    throw new Error('Incomplete GitHub release listing')
  }
  const files=b=>[[b.m.filename,b.dmg],['appcast.xml',b.xml],['SHA256SUMS.txt',b.sums]]
  async function validateTag(tag,commit) {
    version(tag)
    const url='https://api.github.com/repos/'+repository+'/commits/refs%2Ftags%2F'+tag
    const r=await request(url,{headers:{Authorization:'Bearer '+token},redirect:'error',signal:AbortSignal.timeout(30000)})
    requireValid(r.status===200 && JSON.parse((await read(r,10*1024*1024)).toString()).sha===commit,'Release tag does not match the workflow commit')
  }
  async function stage(bundle,commit,notes) {
    const {tag,m}=bundle
    // Post-promotion checks follow the verified feed destination, never the body.
    const githubOnly=m.releaseNotesURL===oldBase+'tag/'+tag
    requireValid(typeof notes==='string' && notes.trim(),'Missing GitHub release body')
    const body=notes+'\n\n<!-- aides-bridge '+commit+' '+m.sha256+' -->'
    const found=await drafts(bundle)
    requireValid(found.length<=1,'Ambiguous existing release')
    const draft=found[0]??await api(releases,'POST',{tag_name:tag,target_commitish:commit,
      name:'Aides '+m.version,body,draft:true,prerelease:false})
    const matches=r=>r.id===draft.id && r.tag_name===tag && r.draft===true && r.prerelease===false
      && r.body===body
    requireValid(validID(draft.id) && matches(draft),'A different release exists. Refusing to change it.')
    const assets=files(bundle)
    requireValid(draft.assets.every(a=>assets.some(([name])=>a.name===name)),'Unexpected draft contents')
    for (const [name,data] of assets) {
      const current=draft.assets.some(a=>a.name===name) ? asset(draft,name)
        : await api(uploads+'/'+draft.id+'/assets?name='+encodeURIComponent(name),'POST',data)
      requireValid(validID(current.id) && current.name===name && current.state==='uploaded' && current.size===data.length
        && (await bytes(releases+'/assets/'+current.id,data.length,true)).equals(data),'Draft asset conflict at '+name)
    }
    const inspect=async()=>{
      const latest=await api(releases+'/'+draft.id)
      requireValid(matches(latest) && latest.assets.length===assets.length,'Draft changed during publication')
      for (const [name,data] of assets) {
        const a=asset(latest,name)
        requireValid(a.size===data.length && (a.digest ? a.digest==='sha256:'+sha(data)
          : (await bytes(releases+'/assets/'+a.id,data.length,true)).equals(data)), 'Unexpected draft digest for '+name)
      }
    }
    await inspect()
    return async()=>{
      await inspect()
      const live=await api(releases+'/'+draft.id,'PATCH',{draft:false,make_latest:'true'})
      requireValid(live.id===draft.id && live.tag_name===tag && !live.draft,'GitHub release was not published')
      // Retry only public reads. Never repeat an uncertain write.
      for (const wait of [0,5000,15000,45000,60000]) {
        if (wait) await pause(wait)
        try {
          const confirmed=await latest(githubOnly)
          if (confirmed.id===draft.id && confirmed.tag===tag && confirmed.bridge!==githubOnly
            && confirmed.digest===m.sha256 && confirmed.xml.equals(bundle.xml)) return
        } catch { /* A public redirect may still resolve to the preceding release. */ }
      }
      throw new Error('GitHub latest did not converge. Inspect both legacy update paths.')
    }
  }
  return {latest,stage,validateTag}
}
