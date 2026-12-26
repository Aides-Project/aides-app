import { mkdirSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { bundle, metadata, feed, verifyPair, publicKey, compare, requireValid, repository, sha } from './artifacts.mjs'
import { downloads } from './downloads.mjs'
import { releaseBody } from './notes.mjs'
import { github } from './bridge.mjs'
import { checkPredecessor } from './plan.mjs'

function checkAdvance(m,prior) {
  requireValid(compare(m.version,prior.version)>0 && m.build>prior.build,'Both version and Sparkle build must increase')
}
async function confirmWrite(store,path,bytes,before) {
  if (!before?.bytes.equals(bytes)) await store.put(path,bytes,before?.etag)
  const result=await store.get(path)
  requireValid(result?.bytes.equals(bytes),'Origin changed at '+path)
  await store.confirm(path,bytes)
  return result
}
async function ensureUnchanged(store,path,expected) {
  const actual=await store.get(path)
  requireValid(actual?.etag===expected?.etag && (!expected || actual.bytes.equals(expected.bytes)),
    'Concurrent publication detected at '+path)
}
function checkLegacy(legacy,input) {
  requireValid(legacy.build>=9 && compare(legacy.version,'0.5.0')>=0,'Unexpected GitHub release regression')
  if (legacy.version===input.m.version) {
    requireValid(legacy.bridge && legacy.tag===input.tag && legacy.digest===input.m.sha256
      && legacy.xml.equals(input.xml),'An incompatible GitHub release already exists')
  } else {
    checkPredecessor(input.m.version,legacy)
    checkAdvance(input.m,legacy)
  }
}

// The workflow verifies the tag and Developer ID, notarization, stapling, and
// Sparkle signatures before this step. Keep the exact same inputs on retry.
export async function deliver(input,{store,github,commit,save,key=publicKey,notesRoot}) {
  const {m,xml,record,sums,dmg}=input
  await github.validateTag(input.tag,commit)
  const legacy=await github.latest()
  checkLegacy(legacy,input)
  const oldFeed=await store.get('appcast.xml'),oldRecord=await store.get('latest.json')
  const resuming=oldFeed?.bytes.equals(xml), complete=oldRecord?.bytes.equals(record)
  if (oldRecord) {
    const previous=metadata(oldRecord.bytes)
    requireValid(oldFeed,'Missing prior appcast. Recover the pointer before retrying.')
    if (complete) requireValid(resuming,'Unexpected stable feed for this version')
    else {
      checkAdvance(m,previous)
      if (!resuming) verifyPair(previous,feed(oldFeed.bytes,key))
    }
    requireValid(legacy.bridge || complete,'Finish the previous GitHub bridge before advancing again')
  } else {
    requireValid(!oldFeed || resuming,'Incomplete prior release. Retry the original bundle.')
    requireValid(!legacy.bridge,'The public bridge exists but the new stable metadata is missing')
  }
  if (legacy.bridge) {
    const prior=metadata(oldRecord.bytes)
    if (prior.version===legacy.version) {
      requireValid(prior.build===legacy.build && prior.sha256===legacy.digest,
        'The same bridge version has different bytes on GitHub and the current channel')
    } else checkAdvance(prior,legacy)
  }
  const copy=releaseBody(input.tag,'production',{root:notesRoot,commit})
  await store.notes(m.releaseNotesURL)
  const paths = [[m.filename,dmg],['SHA256SUMS.txt',sums],['release.json',record]]
  for (const [name,bytes] of paths) {
    const path=m.version+'/'+name
    const before=await store.get(path)
    requireValid(!before||before.bytes.equals(bytes),'Cannot replace immutable '+path)
    await confirmWrite(store,path,bytes,before)
  }

  const finishBridge=legacy.bridge ? undefined : await github.stage(input,commit,copy)
  await save(oldFeed,oldRecord)
  await github.validateTag(input.tag,commit)
  if (finishBridge) {
    const before=await github.latest()
    requireValid(before.id===legacy.id && before.xml.equals(legacy.xml) && before.digest===legacy.digest,
      'Legacy channel changed before promotion')
  }
  await ensureUnchanged(store,'appcast.xml',oldFeed)
  await ensureUnchanged(store,'latest.json',oldRecord)
  const promoted=await confirmWrite(store,'appcast.xml',xml,oldFeed)
  await ensureUnchanged(store,'appcast.xml',promoted)
  const latest=await confirmWrite(store,'latest.json',record,oldRecord)
  await ensureUnchanged(store,'appcast.xml',promoted)
  await ensureUnchanged(store,'latest.json',latest)
  if (finishBridge) await finishBridge()
  else {
    const current=await github.latest()
    requireValid(current.bridge && current.id===legacy.id && current.xml.equals(legacy.xml)
      && current.digest===legacy.digest,'Legacy channel changed during publication')
  }
  return {version:m.version,build:m.build,sha256:m.sha256,commit,
    bridge:finishBridge?input.tag:legacy.tag,changed:Boolean(finishBridge||!complete)}
}

export async function deliverGitHub(input,{github,commit,notesRoot}) {
  const {m,tag,xml}=input
  requireValid(m.version==='0.8.2' && m.build>19,'GitHub delivery is limited to 0.8.2 after build 19')
  await github.validateTag(tag,commit)
  const old=await github.latest(true)
  const summary={version:m.version,build:m.build,sha256:m.sha256,commit,tag}
  if (old.tag===tag) {
    requireValid(old.digest===m.sha256 && old.xml.equals(xml),'Conflicting GitHub release')
    return {...summary,changed:false}
  }
  checkPredecessor(m.version,old)
  const notes=releaseBody(tag,'github',{root:notesRoot,commit})
  const publish=await github.stage(input,commit,notes)
  await github.validateTag(tag,commit)
  const current=await github.latest(true)
  requireValid(current.id===old.id && current.xml.equals(old.xml) && current.digest===old.digest,
    'GitHub latest changed before promotion')
  await publish()
  return {...summary,changed:true}
}

function recovery(root) {
  return async (previousFeed,previousRecord)=>{
    const dir=join(root,'aides-macos-recovery')
    mkdirSync(dir,{recursive:true,mode:0o700})
    const inventory={}
    for (const [file,item] of [['appcast.xml',previousFeed],['latest.json',previousRecord]]) {
      inventory[file]=item?{etag:item.etag,sha256:sha(item.bytes)}:null
      if (item) writeFileSync(join(dir,file),item.bytes,{flag:'wx',mode:0o600})
    }
    writeFileSync(join(dir,'previous.json'),JSON.stringify(inventory,null,2)+'\n',{flag:'wx',mode:0o600})
  }
}

async function main() {
  const [directory,tag]=process.argv.slice(2),env=process.env
  requireValid(process.argv.length===4 && directory && tag,'Usage: node scripts/macos/deliver/publish.mjs dist TAG')
  requireValid(env.GITHUB_ACTIONS==='true' && env.GITHUB_REPOSITORY===repository &&
    env.GITHUB_EVENT_NAME==='push' && env.GITHUB_REF==='refs/tags/'+tag && env.RUNNER_TEMP
    && /^(?:[a-f0-9]{40}|[a-f0-9]{64})$/.test(env.GITHUB_SHA),'Require a trusted macOS release tag workflow')
  const input=bundle(directory,tag,publicKey,env.AIDES_RELEASE_CHANNEL)
  const options={github:github(env.GH_TOKEN),commit:env.GITHUB_SHA}
  const summary=env.AIDES_RELEASE_CHANNEL==='github'
    ? await deliverGitHub(input,options)
    : await deliver(input,{...options,store:downloads(env),save:recovery(env.RUNNER_TEMP)})
  console.log(JSON.stringify(summary))
}
if (import.meta.main) await main()
