import { test } from 'node:test'
import assert from 'node:assert/strict'
import { generateKeyPairSync, sign } from 'node:crypto'
import { mkdtempSync, mkdirSync, writeFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { bundle, base, oldBase, metadata, feed, repository, sha, version } from './artifacts.mjs'
import { github } from './bridge.mjs'
import { downloads } from './downloads.mjs'
import { deliver, deliverGitHub } from './publish.mjs'
import vectors from '../../../distribution/vectors.json' with {type:'json'}

// Every request is handled locally and every signature uses a disposable key.
const {privateKey,publicKey:key}=generateKeyPairSync('ed25519')
const ed=bytes=>sign(null,bytes,privateKey).toString('base64')
const commit='a'.repeat(40)
function fixture(t,tag='v0.6.0',build=10,legacy=false) {
  const directory=mkdtempSync(join(tmpdir(),'macos-distribution-'))
  t.after(()=>rmSync(directory,{recursive:true,force:true}))
  const v=version(tag), filename='Aides-'+v+'-arm64.dmg'
  const dmg=Buffer.from('synthetic update '+tag+' #'+build)
  const m={...vectors.example,version:v,build,filename,sha256:sha(dmg),sizeBytes:dmg.length,
    checksumsURL:base+v+'/SHA256SUMS.txt',downloadURL:base+v+'/'+filename,
    releaseNotesURL:'https://aides.dev/changelog/'+v}
  if (legacy) {
    m.downloadURL=oldBase+'download/'+tag+'/'+filename
    m.checksumsURL=oldBase+'download/'+tag+'/SHA256SUMS.txt'
    m.releaseNotesURL=oldBase+'tag/'+tag
  }
  const url=m.downloadURL
  const body=Buffer.from(`<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
    <channel><item><sparkle:version>${build}</sparkle:version><sparkle:shortVersionString>${v}</sparkle:shortVersionString>
    <sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion><sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>
    <sparkle:fullReleaseNotesLink>${m.releaseNotesURL}</sparkle:fullReleaseNotesLink>
    <enclosure url="${url}" length="${dmg.length}" sparkle:edSignature="${ed(dmg)}"></enclosure>
    </item></channel></rss>`)
  const xml=Buffer.concat([body,Buffer.from('<!-- sparkle-signatures:\nedSignature: '+ed(body)+'\nlength: '+body.length+'\n-->\n')])
  const files={[filename]:dmg,'SHA256SUMS.txt':Buffer.from(sha(dmg)+'  '+filename+'\n'),'appcast.xml':xml}
  for (const [name,bytes] of Object.entries(files)) writeFileSync(join(directory,name),bytes)
  writeFileSync(join(directory,'release.json'),JSON.stringify(m))
  return {tag,m,directory,files,input:bundle(directory,tag,key,legacy?'github':'production')}
}
const api='https://api.github.com/repos/'+repository
const account='0'.repeat(32)
const origin='https://'+account+'.r2.cloudflarestorage.com/aides-downloads/macos/'
const json=(x,status=200)=>Response.json(x,{status})

function environment(t,githubOnly=false,old=githubOnly?fixture(t,'0.9.3',28,true):fixture(t,'0.5.0',9,true)) {
  const notesRoot=mkdtempSync(join(tmpdir(),'delivery-copy-'))
  t.after(()=>rmSync(notesRoot,{recursive:true,force:true}))
  const copy=version=>({version,
    en:{added:['New in '+version],improved:['Faster search.'],fixed:['Fixed scrolling.']},
    zh:{added:['新增功能 '+version],improved:['加快搜索。'],fixed:['修复滚动问题。']}
  })
  writeFileSync(join(notesRoot,'notes.json'),JSON.stringify([copy(githubOnly?'0.9.4':'0.5.0')]))
  if (!githubOnly) {
    mkdirSync(join(notesRoot,'upcoming'))
    for (const v of ['0.6.0','0.7.0','0.8.0','0.8.1','0.8.2','0.8.3','0.8.4','0.8.5','0.8.6','0.9.0','0.9.1','0.9.2','0.9.3','0.9.4','0.9.5'])
      writeFileSync(join(notesRoot,'upcoming',v+'.json'),JSON.stringify(copy(v)))
  }
  const assets=new Map()
  function asset(name,bytes) {
    const id=assets.size+1
    assets.set(id,bytes)
    return {id,name,state:'uploaded',size:bytes.length,digest:'sha256:'+sha(bytes)}
  }
  const state={requests:[],writes:[],saved:[],objects:new Map(),draft:null,
    live:{id:1,tag_name:old.tag,draft:false,prerelease:false,assets:Object.entries(old.files).map(([name,b])=>asset(name,b))}}
  const request=async(url,options)=>{
    const {method='GET',headers={},body}=options
    state.requests.push(url)
    if (state.interrupt?.(url,options)) throw new Error('Simulated interruption')
    if (url.startsWith(origin)) {
      const path=url.slice(origin.length), stored=state.objects.get(path)
      assert.ok(headers.authorization.startsWith('AWS4-HMAC-SHA256 '))
      assert.equal(headers['x-amz-content-sha256'],sha(body??''))
      if (method==='PUT') {
        state.writes.push(path)
        if (stored) {
          assert.ok(['latest.json','appcast.xml'].includes(path))
          if (headers['if-match']!==stored.etag) return new Response(null,{status:412})
        } else assert.equal(headers['if-none-match'],'*')
        state.objects.set(path,{bytes:body,etag:'"'+sha(body)+'"',type:headers['content-type']})
        return new Response()
      }
      assert.equal(method,'GET')
      return stored?new Response(stored.bytes,{headers:{etag:stored.etag}}):new Response('<Code>NoSuchKey</Code>',{status:404})
    }
    if (url.startsWith(base)) {
      assert.equal(headers.Authorization,undefined)
      const obj=state.objects.get(url.slice(base.length))
      assert.ok(obj)
      if (headers.Range && !state.ignoreRange) {
        const start=Number(headers.Range.match(/^bytes=(\d+)-$/)[1])
        return new Response(obj.bytes.subarray(start),{status:206,headers:{'Content-Range':'bytes '+start+'-'+(obj.bytes.length-1)+'/'+obj.bytes.length}})
      }
      return new Response(obj.bytes,{headers:{'Content-Type':obj.type,'Content-Length':String(obj.bytes.length)}})
    }
    if (url.startsWith('https://aides.dev/changelog/')||url.startsWith('https://aides.dev/zh/changelog/')) {
      assert.equal(options.redirect,'error')
      assert.equal(headers.Authorization,undefined)
      const language=url.includes('/zh/')?'zh-Hans':'en'
      const body=`<html lang="${language}"><title>Aides ${url.split('/').at(-1)}</title><link rel="canonical" href="${url}"></html>`
      return new Response(state.notes?.(body,language)??body,{headers:{'Content-Type':'text/html'}})
    }
    if (url.startsWith(api+'/commits/')) return json({sha:state.tagMoved?'b'.repeat(40):commit})
    if (url===api+'/releases/latest') {
      assert.equal(headers.Authorization,'Bearer example')
      assert.equal(options.redirect,'error')
      return json(state.live)
    }
    if (url.startsWith(oldBase+'latest/download/')) {
      assert.equal(headers.Authorization,undefined)
      const asset=state.live.assets.find(a=>a.name===url.split('/').at(-1))
      return new Response(assets.get(asset.id))
    }
    if (url.includes('release-assets.githubusercontent.com')) {
      assert.equal(headers.Authorization,undefined)
      return new Response(assets.get(+url.split('/').at(-1)))
    }
    assert.equal(headers.Authorization,'Bearer example')
    if (url.startsWith(api+'/releases?')) return json([state.live,...(state.draft?[state.draft]:[])])
    if (url===api+'/releases' && method==='POST') {
      assert.equal(state.draft,null)
      state.draft={...JSON.parse(body),id:2,assets:[]}
      assert.equal(state.draft.draft,true)
      return json(state.draft,201)
    }
    if (url.startsWith('https://uploads.github.com/repos/'+repository+'/releases/2/assets?')) {
      const record=asset(new URL(url).searchParams.get('name'),body)
      state.draft.assets.push(record)
      return json(record,201)
    }
    if (url.startsWith(api+'/releases/assets/'))
      return Response.redirect('https://release-assets.githubusercontent.com/asset/'+url.split('/').at(-1),302)
    if (url===api+'/releases/2') {
      if (method==='PATCH') {
        assert.deepEqual(JSON.parse(body),{draft:false,make_latest:'true'})
        if (githubOnly) assert.equal(state.objects.size,0)
        else assert.ok(state.objects.has('appcast.xml') && state.objects.has('latest.json'))
        state.live={...state.draft,draft:false}
        state.draft=null
        state.writes.push('GitHub latest')
        return json(state.live)
      }
      return json(state.draft)
    }
    assert.fail('Unexpected endpoint '+url)
  }
  const store=downloads({CLOUDFLARE_ACCOUNT_ID:account,R2_ACCESS_KEY_ID:'test',R2_SECRET_ACCESS_KEY:'test'},request,async()=>{})
  const client=github('example',request,async()=>{},key)
  state.store=store
  state.notesRoot=notesRoot
  state.publishGitHub=input=>deliverGitHub(input,{github:client,commit,notesRoot})
  state.run=input=>deliver(input,{store,github:client,key,commit,notesRoot,save:async(...x)=>state.saved.push(x)})
  return state
}

test('shared metadata cases, duplicate fields and invalid inputs',()=>{
  const bytes=Buffer.from(JSON.stringify(vectors.example))
  assert.deepEqual(metadata(bytes),vectors.example)
  for (const patch of vectors.reject) assert.throws(()=>metadata(Buffer.from(JSON.stringify({...vectors.example,...patch}))))
  assert.throws(()=>metadata(Buffer.from('{"build":1,'+bytes.toString().slice(1))))
  assert.throws(()=>metadata(Buffer.alloc(16385)))
})
test('the uploader rejects invalid signatures, mismatched tag or architecture and extra files before any request',t=>{
  const {directory,input}=fixture(t)
  assert.throws(()=>bundle(directory,input.tag))
  assert.throws(()=>bundle(directory,'0.7.0',key))
  const corrupted=Buffer.from(input.xml)
  corrupted[100]^=1
  assert.throws(()=>feed(corrupted,key))
  writeFileSync(join(directory,'extra.txt'),'test')
  assert.throws(()=>bundle(directory,input.tag,key))
})
test('both legacy clients discover a bridge, then subsequent releases preserve its assets and point to the new channel',async t=>{
  const env=environment(t),first=fixture(t).input,next=fixture(t,'0.7.0',11).input
  const published=await env.run(first)
  assert.equal(published.bridge,first.tag)
  assert.ok(env.live.body.includes('New in 0.6.0') && !env.live.body.includes('新增功能 0.6.0'))
  assert.ok(env.live.body.includes(first.m.releaseNotesURL))
  assert.ok(env.live.body.endsWith('<!-- aides-bridge '+commit+' '+first.m.sha256+' -->'))
  assert.deepEqual(env.writes.slice(-3),['appcast.xml','latest.json','GitHub latest'])
  const saved=structuredClone(env.live)
  assert.equal((await env.run(first)).changed,false)
  assert.equal((await env.run(next)).bridge,first.tag)
  assert.deepEqual(env.live,saved)
  assert.deepEqual(env.saved.at(-1).map(x=>x.bytes),[first.xml,first.record])
  assert.equal(env.writes.filter(x=>x==='GitHub latest').length,1)
  await assert.rejects(env.run(first),/increase/)
  await assert.rejects(env.run(fixture(t,'0.8.0',11).input),/increase/)
})
test('interrupted drafts and half-promoted feeds resume using identical bytes',async t=>{
  const env=environment(t),input=fixture(t).input
  env.interrupt=url=>url.includes('uploads.github.com')&&url.includes('appcast.xml')
  await assert.rejects(env.run(input),/interruption/)
  assert.equal(env.draft.assets.length,1)
  assert.equal(env.objects.has('appcast.xml'),false)
  env.interrupt=(url,o)=>url===origin+'latest.json' && o.method==='PUT'
  await assert.rejects(env.run(input),/interruption/)
  assert.equal(env.live.tag_name,'0.5.0')
  assert.equal(env.objects.get('appcast.xml').bytes.equals(input.xml),true)
  env.interrupt=(url,o)=>o.method==='PATCH'
  await assert.rejects(env.run(input),/interruption/)
  assert.equal(env.live.tag_name,'0.5.0')
  env.interrupt=undefined
  await env.run(input)
  assert.equal(env.live.tag_name,input.tag)
  assert.equal(env.writes.filter(x=>x==='appcast.xml').length,1)
})
test('same-version conflicts, missing Range, moved tag and unrelated drafts fail closed',async t=>{
  const input=fixture(t).input
  const conflict=environment(t)
  conflict.objects.set(input.m.version+'/'+input.m.filename,{bytes:Buffer.from('different'),etag:'"abcd"'})
  await assert.rejects(conflict.run(input),/immutable/)
  assert.equal(conflict.writes.length,0)
  const range=environment(t)
  range.ignoreRange=true
  await assert.rejects(range.run(input),/resume/)
  assert.equal(range.objects.has('appcast.xml'),false)
  const moved=environment(t)
  moved.tagMoved=true
  await assert.rejects(moved.run(input),/tag/)
  assert.equal(moved.writes.length,0)
  const unrelated=environment(t)
  unrelated.draft={id:2,tag_name:input.tag,draft:true,prerelease:false,body:'unrelated',assets:[]}
  await assert.rejects(unrelated.run(input),/different release/)
  assert.equal(unrelated.draft.assets.length,0)
})
test('a competing writer cannot replace a pointer with stale ETags',async t=>{
  const env=environment(t)
  await env.run(fixture(t).input)
  env.interrupt=(url,o)=>{
    if (url===origin+'appcast.xml' && o.method==='PUT') env.objects.get('appcast.xml').etag='"abcdef"'
    return false
  }
  await assert.rejects(env.run(fixture(t,'0.7.0',11).input),/412/)
  assert.equal(metadata(env.objects.get('latest.json').bytes).version,'0.6.0')
})

test('failed public checks and redirect attempts stop before promoting a draft',async t=>{
  const input=fixture(t).input
  const env=environment(t)
  env.interrupt=url=>url===base+'appcast.xml'
  await assert.rejects(env.run(input),/interruption/)
  assert.equal(env.live.tag_name,'0.5.0')
  assert.ok(env.draft)
  assert.equal(env.objects.has('latest.json'),false)
  const requests=[]
  const client=github('example',async (url,o)=>{
    requests.push(url)
    if (url===api+'/releases/latest') return json(env.live)
    assert.equal(o.headers?.Authorization,undefined)
    return Response.redirect('https://example.invalid/file')
  },async()=>{},key)
  await assert.rejects(client.latest(),/destination/)
  assert.equal(requests.length,2)
})

test('the production entry point refuses local execution before any writes',async()=>{
  const {spawnSync}=await import('node:child_process')
  const result=spawnSync(process.execPath,['scripts/macos/deliver/publish.mjs','dist','v0.6.0'],{
    cwd:new URL('../../../',import.meta.url),env:{},encoding:'utf8'
  })
  assert.notEqual(result.status,0)
  assert.match(result.stderr,/trusted macOS release tag/)
})

test('a concurrent legacy release or conflicting bridge metadata leaves pointers unchanged',async t=>{
  const input=fixture(t).input
  const concurrent=environment(t)
  let reads=0
  concurrent.interrupt=url=>{
    if (url===api+'/releases/latest' && ++reads===2) concurrent.live.id=28
    return false
  }
  await assert.rejects(concurrent.run(input),/Legacy channel changed before promotion/)
  assert.equal(concurrent.objects.has('appcast.xml'),false)
  const env=environment(t)
  await env.run(input)
  const old=env.objects.get('latest.json')
  old.bytes=Buffer.from(JSON.stringify({...input.m,sha256:'0'.repeat(64)}))
  await assert.rejects(env.run(fixture(t,'0.7.0',11).input),/different bytes/)
  assert.equal(env.objects.has('0.7.0/release.json'),false)
})

test('derive the checksum and immutable release record from the exact signed archive',async t=>{
  const {record}=await import('./record.mjs')
  const {input,m,directory,tag}=fixture(t)
  const archive=join(directory,m.filename)
  for (const file of ['release.json','SHA256SUMS.txt']) rmSync(join(directory,file))
  assert.throws(()=>record(archive,tag,m.build+1,'15.0','arm64',key))
  assert.throws(()=>record(archive,tag,m.build,'15.0','x86_64',key))
  record(archive,tag,m.build,'15.0','arm64',key)
  const result=bundle(directory,tag,key)
  assert.deepEqual(result.dmg,input.dmg)
  assert.deepEqual(result.sums,input.sums)
  assert.equal(result.m.sha256,m.sha256)
  assert.throws(()=>record(archive,tag,m.build,'15.0','arm64',key))
})

test('a workflow number reset cannot lower the signed build or repeat an existing tag',async t=>{
  const {nextBuild}=await import('./plan.mjs')
  const prior={bridge:false,version:'0.5.0',build:9}
  assert.equal(await nextBuild('v0.6.0',1,prior),10)
  await assert.rejects(nextBuild('0.5.0',12,prior))
  const {input}=fixture(t,'0.7.1',22)
  const reader=async url=>new Response(url.endsWith('appcast.xml')?input.xml:input.record)
  const bridge={bridge:true,version:'0.6.0',build:10}
  assert.equal(await nextBuild('0.8.0',2,bridge,reader,key),23)
  assert.equal(await nextBuild('0.8.0',24,bridge,reader,key),24)
  await assert.rejects(nextBuild('0.7.1',24,bridge,reader,key))
  await assert.rejects(nextBuild('0.8.0',24,bridge,reader))
  await assert.rejects(nextBuild('0.8.0',24,bridge,async()=>new Response(null,{status:503}),key))
})

test('0.9.3 (28) updates from GitHub alone, retries preserve signed assets',async t=>{
  for (const tag of ['0.9.4','v0.9.4']) {
    const state=environment(t,true),{input,directory}=fixture(t,tag,29,true)
    assert.throws(()=>bundle(directory,tag,key))
    assert.throws(()=>bundle(directory,tag,key,'invalid'))
    assert.throws(()=>bundle(directory,tag==='0.9.4'?'v0.9.4':'0.9.4',key,'github'))
    assert.throws(()=>bundle(directory,tag,undefined,'github'))
    await assert.rejects(state.publishGitHub(fixture(t,tag,28,true).input))
    await assert.rejects(state.publishGitHub(fixture(t,'0.9.5',29,true).input))
    const stale=environment(t,true,fixture(t,'0.9.3',18,true))
    await assert.rejects(stale.publishGitHub(input),/0.9.3/)
    assert.deepEqual(stale.writes,[])
    state.interrupt=url=>url.endsWith('assets?name=appcast.xml')
    await assert.rejects(state.publishGitHub(input),/interruption/)
    assert.equal(state.live.tag_name,'0.9.3')
    state.interrupt=null
    assert.equal((await state.publishGitHub(input)).changed,true)
    assert.equal(state.live.tag_name,tag)
    assert.ok(state.live.body.startsWith('## Aides '+input.m.version+' release notes'))
    assert.match(state.live.body, /^- [A-Za-z]/m)
    assert.doesNotMatch(state.live.body, /\p{Script=Han}/u)
    assert.doesNotMatch(state.live.body, /https:/)
    assert.ok(state.live.body.endsWith('<!-- aides-bridge '+commit+' '+input.m.sha256+' -->'))
    assert.deepEqual(state.live.assets.map(a=>a.name),['Aides-0.9.4-arm64.dmg','appcast.xml','SHA256SUMS.txt'])
    assert.equal((await state.publishGitHub(input)).changed,false)
    await assert.rejects(state.publishGitHub(fixture(t,tag,30,true).input),/Conflicting/)
    assert.deepEqual(state.writes,['GitHub latest'])
    assert.ok(state.requests.every(url=>['github.com','api.github.com','uploads.github.com',
      'release-assets.githubusercontent.com'].includes(new URL(url).hostname)))
  }
})

test('0.9.4 requires the signed 0.9.3 (28) predecessor in planning and at promotion',async t=>{
  const {nextBuild}=await import('./plan.mjs')
  const prior={version:'0.9.3',build:28,bridge:false}
  for (const tag of ['0.9.4','v0.9.4']) {
    assert.equal(await nextBuild(tag,1,prior),29)
    assert.equal(await nextBuild(tag,30,prior),30)
    const {input}=fixture(t,tag,29)
    for (const [version,build] of [['0.7.4',16],['0.9.3',18],['0.9.3',29]]) {
      await assert.rejects(nextBuild(tag,29,{version,build,bridge:false}),/0.9.3/)
      const env=environment(t,false,fixture(t,version,build,true))
      await assert.rejects(env.run(input),/0.9.3/)
      assert.deepEqual(env.writes,[])
      assert.equal(env.draft,null)
    }
    await assert.rejects(nextBuild(tag,29,{...prior,bridge:true},async()=>assert.fail('wrong channel')),/0.9.3/)
    const env=environment(t,false,fixture(t,'0.9.3',28,true))
    await assert.rejects(env.run(fixture(t,tag,28).input),/increase/)
    assert.equal((await env.run(input)).bridge,tag)
    assert.equal((await env.run(input)).changed,false)
    const legacy=structuredClone(env.live)
    assert.equal(legacy.tag_name,tag)
    assert.deepEqual(legacy.assets.map(a=>a.name),['Aides-0.9.4-arm64.dmg','appcast.xml','SHA256SUMS.txt'])
    assert.equal(legacy.assets[0].digest,'sha256:'+input.m.sha256)
    const next=fixture(t,'0.9.5',30).input
    assert.equal((await env.run(next)).bridge,tag)
    assert.deepEqual(env.live,legacy)
    assert.deepEqual(env.saved.at(-1).map(x=>x.bytes),[input.xml,input.record])
    assert.equal(env.writes.filter(x=>x==='GitHub latest').length,1)
    await assert.rejects(env.run(input),/increase/)
  }
})

test('both matching localized changelogs must be public before production writes',async t=>{
  const {input}=fixture(t,'0.9.4',29)
  for (const patch of [
    (html,lang)=>lang==='zh-Hans'?'unavailable':html,
    html=>html.replace('lang="en"','lang="zh-Hans"'),
    html=>html.replace('Aides 0.9.4','Aides 0.9.40'),
    html=>html.replace('Aides 0.9.4','Aides 0.9.3'),
    html=>html.replace('changelog/0.9.4','changelog/0.9.3')
  ]) {
    const env=environment(t,false,fixture(t,'0.9.3',28,true))
    env.notes=patch
    await assert.rejects(env.run(input),/release notes/)
    assert.deepEqual(env.writes,[])
    assert.equal(env.draft,null)
  }
})

test('recover a half-promoted second update without replacing the first bridge or immutable downloads',async t=>{
  const env=environment(t,false,fixture(t,'0.9.3',28,true))
  const bridge=fixture(t,'0.9.4',29).input,next=fixture(t,'0.9.5',30).input
  await env.run(bridge)
  const savedGitHub=structuredClone(env.live)
  env.interrupt=(url,o)=>url===origin+'latest.json' && o.method==='PUT'
  await assert.rejects(env.run(next),/interruption/)
  env.interrupt=undefined
  const [savedFeed,savedRecord]=env.saved.at(-1)
  assert.deepEqual([savedFeed.bytes,savedRecord.bytes],[bridge.xml,bridge.record])
  const changed=await env.store.get('appcast.xml')
  assert.deepEqual(changed.bytes,next.xml)
  assert.deepEqual((await env.store.get('latest.json')).bytes,bridge.record)
  // Rehearse conditional recovery only in the isolated transport.
  await assert.rejects(env.store.put('appcast.xml',bridge.xml,savedFeed.etag),/412/)
  await env.store.put('appcast.xml',savedFeed.bytes,changed.etag)
  await env.store.confirm('appcast.xml',bridge.xml)
  await env.store.confirm('latest.json',bridge.record)
  for (const input of [bridge,next]) {
    await env.store.confirm(input.m.version+'/'+input.m.filename,input.dmg)
  }
  assert.deepEqual(env.live,savedGitHub)
  assert.equal((await env.run(bridge)).changed,false)
  assert.equal((await env.run(next)).changed,true)
  assert.deepEqual(env.live,savedGitHub)
})

test('missing source copy prevents writes on either channel even with a live preview',async t=>{
  for (const githubOnly of [true,false]) {
    const env=environment(t,githubOnly,fixture(t,'0.9.3',28,true))
    const {input}=fixture(t,'0.9.4',29,githubOnly)
    if (githubOnly) writeFileSync(join(env.notesRoot,'notes.json'),'[]')
    else rmSync(join(env.notesRoot,'upcoming','0.9.4.json'))
    await assert.rejects(githubOnly ? env.publishGitHub(input) : env.run(input),/Missing/)
    assert.deepEqual(env.writes,[])
    assert.equal(env.draft,null)
    assert.equal(env.objects.size,0)
  }
})

test('a modified draft is never overwritten or promoted by an interrupted release retry',async t=>{
  const env=environment(t,true),{input}=fixture(t,'0.9.4',29,true)
  env.interrupt=url=>url.includes('uploads.github.com')
  await assert.rejects(env.publishGitHub(input),/interruption/)
  env.interrupt=null
  env.draft.body='hand-edited copy'
  await assert.rejects(env.publishGitHub(input),/different release/)
  assert.equal(env.draft.body,'hand-edited copy')
  assert.deepEqual(env.writes,[])
  assert.equal(env.live.tag_name,'0.9.3')
})
