import { readFileSync, statSync, writeFileSync } from 'node:fs'
import { basename, dirname, join } from 'node:path'
import { destinations, bundle, feed, publicKey, metadata, requireValid, sha, verifyDMG, verifyPair, version } from './artifacts.mjs'

// Called only after checking the final mounted disk image. Never derive the
// digest from the app, a draft archive or the pre-notarization disk image.
export function record(dmgPath,tag,build,minimumSystemVersion,architecture,key=publicKey,channel='production') {
  const folder=dirname(dmgPath), v=version(tag), filename=basename(dmgPath)
  const info=feed(readFileSync(join(folder,'appcast.xml')),key)
  const bytes=readFileSync(dmgPath)
  verifyDMG(info,bytes,key)
  const data={
    schemaVersion:1,version:v,build,
    publishedAt:statSync(dmgPath).mtime.toISOString().replace(/\.\d{3}Z$/,'Z'),
    minimumSystemVersion,architecture,filename,sizeBytes:bytes.length,sha256:sha(bytes),
    ...destinations(v,tag,channel)
  }
  const json=Buffer.from(JSON.stringify(data,null,2)+'\n')
  verifyPair(metadata(json,channel,tag),info)
  writeFileSync(join(folder,'SHA256SUMS.txt'),data.sha256+'  '+filename+'\n',{flag:'wx'})
  writeFileSync(join(folder,'release.json'),json,{flag:'wx'})
}

if (import.meta.main) {
  const [dmg,tag,build,system,architecture]=process.argv.slice(2)
  requireValid([5,7].includes(process.argv.length),'Expected a DMG, tag, build and optional verified system and architecture')
  const channel=process.env.AIDES_RELEASE_CHANNEL
  if (system) record(dmg,tag,Number(build),system,architecture,publicKey,channel)
  const current=bundle(dirname(dmg),tag,publicKey,channel)
  requireValid(String(current.m.build)===build,'Build mismatch after publication staging')
  console.log('Validated release '+current.m.version+' ('+build+'), SHA-256 '+current.m.sha256)
}
