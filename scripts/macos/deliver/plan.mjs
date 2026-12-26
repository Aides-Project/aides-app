import { appendFileSync } from 'node:fs'
import { base, compare, feed, metadata, requireValid, verifyPair, version } from './artifacts.mjs'
import { releaseBody } from './notes.mjs'
import { github } from './bridge.mjs'
import { checkNotes, read } from './downloads.mjs'

// A valid but stale GitHub latest must not reset the first production build.
// Check again in the delivery job, after packaging and notarization.
export function checkPredecessor(v,old) {
  if (v==='0.8.2') requireValid(!old.bridge && old.version==='0.8.1' && old.build===19,
    'Expected the signed 0.8.1 (19) GitHub predecessor')
}

export async function nextBuild(tag,run,old,request=fetch,key) {
  const v=version(tag)
  checkPredecessor(v,old)
  requireValid(Number.isSafeInteger(run) && run>0 && compare(v,'0.5.0')>0
    && compare(v,old.version)>0 && old.build>=9,'Use a higher stable version and trusted build number')
  let highest=old.build
  if (old.bridge) {
    const load=async(path,max)=>{
      const r=await request(base+path,{redirect:'error',signal:AbortSignal.timeout(30000)})
      requireValid(r.status===200,'Current production channel unavailable')
      return read(r,max)
    }
    const live=metadata(await load('latest.json',16384))
    verifyPair(live,feed(await load('appcast.xml',1024*1024),key))
    requireValid(compare(v,live.version)>0 && compare(live.version,old.version)>=0 && live.build>=old.build,
      'Check the signed stable head before advancing')
    highest=live.build
  }
  const build=Math.max(run,highest+1)
  requireValid(Number.isSafeInteger(build),'Build number overflow')
  return build
}

if (import.meta.main) {
  const env=process.env
  releaseBody(env.GITHUB_REF_NAME,env.AIDES_RELEASE_CHANNEL,{commit:env.GITHUB_SHA})
  const client=github(env.GH_TOKEN)
  await client.validateTag(env.GITHUB_REF_NAME,env.GITHUB_SHA)
  const githubOnly=env.AIDES_RELEASE_CHANNEL==='github'
  const old=await client.latest(githubOnly)
  if (githubOnly) requireValid(version(env.GITHUB_REF_NAME)==='0.8.2','Expected a GitHub 0.8.2 tag')
  const build=await nextBuild(env.GITHUB_REF_NAME,Number(env.GITHUB_RUN_NUMBER),old)
  if (!githubOnly) await checkNotes('https://aides.dev/changelog/'+version(env.GITHUB_REF_NAME))
  appendFileSync(env.GITHUB_OUTPUT,'build='+build+'\n')
}
