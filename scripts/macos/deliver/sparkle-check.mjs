// macOS-only integration rehearsal. Temporary keys never enter Keychain or the
// production keyring. These inert test apps are never installed or launched.
import { generateKeyPairSync } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, mkdirSync, copyFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { strict as assert } from 'node:assert'
import { bundle, base, oldBase, feed, version } from './artifacts.mjs'
import { record } from './record.mjs'

const tools=resolve(import.meta.dirname,'..')
const scratch=mkdtempSync(join(tmpdir(),'aides-synthetic-feed-'))
const {privateKey,publicKey}=generateKeyPairSync('ed25519')
const privateSeed=privateKey.export({type:'pkcs8',format:'der'}).subarray(-32).toString('base64')
const key=publicKey.export({type:'spki',format:'der'}).subarray(-32).toString('base64')
function stage(tag,build,channel='production') {
  const v=version(tag)
  const url=channel==='github'?oldBase+'latest/download/appcast.xml':base+'appcast.xml'
  const dir=join(scratch,v),image=join(dir,'image'),dist=join(dir,'dist')
  const app=join(image,'Aides.app'),mac=join(app,'Contents','MacOS')
  const plist=join(app,'Contents','Info.plist')
  mkdirSync(mac,{recursive:true})
  mkdirSync(dist)
  copyFileSync(join(tools,'Info.plist'),plist)
  for (const [field,value] of Object.entries({
    CFBundleShortVersionString:v,CFBundleVersion:String(build),SUFeedURL:url,
    SUPublicEDKey:key,SURequireSignedFeed:true,SUVerifyUpdateBeforeExtraction:true
  })) execFileSync('plutil',['-insert',field,typeof value==='boolean'?'-bool':'-string',String(value),plist])
  execFileSync('xcrun',['clang','-x','c','-arch','arm64','-mmacosx-version-min=15.0','-o',join(mac,'AidesDesktop'),'-'],
    {input:'int main(void){return 0;}\n'})
  execFileSync('codesign',['--force','--sign','-',app])
  const file=join(dist,'Aides-'+v+'-arm64.dmg')
  execFileSync('hdiutil',['create','-volname','Aides','-srcfolder',image,'-format','UDZO','-size','32768k',file])
  execFileSync('bash',[join(tools,'appcast.sh'),file,'Aides-Project/aides-app',tag],
    {env:{...process.env,AIDES_RELEASE_CHANNEL:channel,AIDES_SPARKLE_PRIVATE_KEY:privateSeed}})
  record(file,tag,build,'15.0','arm64',publicKey,channel)
  const result=bundle(dist,tag,publicKey,channel)
  assert.throws(()=>bundle(dist,tag,undefined,channel),/signature|signed Sparkle/)
  return result
}
try {
  const old=stage('0.7.2',14,'github'),next=stage('0.7.3',15,'github')
  assert.ok(feed(next.xml,publicKey).build>feed(old.xml,publicKey).build)
  assert.equal(next.m.downloadURL,oldBase+'download/0.7.3/Aides-0.7.3-arm64.dmg')
  assert.equal(next.m.releaseNotesURL,oldBase+'tag/0.7.3')
  const first=stage('v1.2.3',21),second=stage('1.2.4',22)
  assert.ok(feed(second.xml,publicKey).build>feed(first.xml,publicKey).build)
  console.log('Verified GitHub 0.7.2 → 0.7.3 and production signed feeds and arm64 DMGs. Production key rejected all test signatures.')
} finally {
  rmSync(scratch,{force:true,recursive:true})
}
