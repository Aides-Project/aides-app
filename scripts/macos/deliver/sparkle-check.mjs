// macOS-only integration rehearsal. Temporary keys never enter Keychain or the
// production keyring. These inert test apps are never installed or launched.
import { generateKeyPairSync } from 'node:crypto'
import { execFileSync } from 'node:child_process'
import { mkdtempSync, mkdirSync, copyFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { strict as assert } from 'node:assert'
import { bundle, base, oldBase, feed, version } from './artifacts.mjs'
import { fixtureDMG } from './fixture-dmg.mjs'
import { nextBuild } from './plan.mjs'
import { record } from './record.mjs'

const tools=resolve(import.meta.dirname,'..')
const scratch=mkdtempSync(join(tmpdir(),'aides-synthetic-feed-'))
const {privateKey,publicKey}=generateKeyPairSync('ed25519')
const privateSeed=privateKey.export({type:'pkcs8',format:'der'}).subarray(-32).toString('base64')
const key=publicKey.export({type:'spki',format:'der'}).subarray(-32).toString('base64')
async function stage(tag,build,channel='production',options) {
  const v=version(tag)
  const url=channel==='github'?oldBase+'latest/download/appcast.xml':base+'appcast.xml'
  const dir=join(scratch,channel,v),image=join(dir,'image')
  const app=join(image,'Aides.app'),mac=join(app,'Contents','MacOS')
  const plist=join(app,'Contents','Info.plist')
  mkdirSync(mac,{recursive:true})
  copyFileSync(join(tools,'Info.plist'),plist)
  for (const [field,value] of Object.entries({
    CFBundleShortVersionString:v,CFBundleVersion:String(build),SUFeedURL:url,
    SUPublicEDKey:key,SURequireSignedFeed:true,SUVerifyUpdateBeforeExtraction:true
  })) execFileSync('plutil',['-insert',field,typeof value==='boolean'?'-bool':'-string',String(value),plist])
  execFileSync('xcrun',['clang','-x','c','-arch','arm64','-mmacosx-version-min=15.0','-o',join(mac,'AidesDesktop'),'-'],
    {input:'int main(void){return 0;}\n'})
  execFileSync('codesign',['--force','--sign','-',app])
  const {dist,file}=await fixtureDMG(dir,image,v,options)
  execFileSync('bash',[join(tools,'appcast.sh'),file,'Aides-Project/aides-app',tag],
    {env:{...process.env,AIDES_RELEASE_CHANNEL:channel,AIDES_SPARKLE_PRIVATE_KEY:privateSeed}})
  record(file,tag,build,'15.0','arm64',publicKey,channel)
  const result=bundle(dist,tag,publicKey,channel)
  assert.throws(()=>bundle(dist,tag,undefined,channel),/signature|signed Sparkle/)
  return result
}
try {
  // Rehearse a transition from a historical zlib image to today's format.
  const old=await stage('0.7.4',16,'github',{legacyUDZO:true}),next=await stage('0.8.0',17,'github')
  assert.ok(feed(next.xml,publicKey).build>feed(old.xml,publicKey).build)
  assert.equal(next.m.downloadURL,oldBase+'download/0.8.0/Aides-0.8.0-arm64.dmg')
  assert.equal(next.m.releaseNotesURL,oldBase+'tag/0.8.0')
  const previous=await stage('0.8.1',19,'github')
  assert.equal(feed(previous.xml,publicKey).build,19)
  const previous082=await stage('0.8.2',20,'github')
  assert.equal(feed(previous082.xml,publicKey).build,20)
  const previous083=await stage('0.8.3',21,'github')
  assert.equal(feed(previous083.xml,publicKey).build,21)
  const previous084=await stage('0.8.4',22,'github')
  assert.equal(feed(previous084.xml,publicKey).build,22)
  const previous085=await stage('0.8.5',23,'github')
  assert.equal(feed(previous085.xml,publicKey).build,23)
  const previous086=await stage('0.8.6',24,'github')
  assert.equal(feed(previous086.xml,publicKey).build,24)
  const previous090=await stage('0.9.0',25,'github')
  assert.equal(feed(previous090.xml,publicKey).build,25)
  const previous091=await stage('0.9.1',26,'github',{legacyUDZO:true})
  assert.equal(feed(previous091.xml,publicKey).build,26)
  const previous092=await stage('0.9.2',27,'github')
  assert.equal(feed(previous092.xml,publicKey).build,27)
  const prior=await stage('0.9.3',28,'github')
  assert.equal(feed(prior.xml,publicKey).build,28)
  const build=await nextBuild('v0.9.4',1,{...feed(prior.xml,publicKey),bridge:false})
  assert.equal(build,29)
  const update=await stage('0.9.4',build,'github')
  assert.equal(feed(update.xml,publicKey).build,29)
  assert.equal(update.m.downloadURL,oldBase+'download/0.9.4/Aides-0.9.4-arm64.dmg')
  assert.equal(update.m.releaseNotesURL,oldBase+'tag/0.9.4')
  const first=await stage('v0.9.4',build)
  assert.equal(first.m.downloadURL,base+'0.9.4/Aides-0.9.4-arm64.dmg')
  assert.equal(first.m.releaseNotesURL,'https://aides.dev/changelog/0.9.4')
  const load=async url=>{
    assert.ok(url===base+'appcast.xml'||url===base+'latest.json')
    return new Response(url.endsWith('.xml')?first.xml:first.record)
  }
  const secondBuild=await nextBuild('0.9.5',2,{...feed(first.xml,publicKey),bridge:true},load,publicKey)
  assert.equal(secondBuild,30)
  const second=await stage('0.9.5',secondBuild)
  assert.ok(feed(second.xml,publicKey).build>feed(first.xml,publicKey).build)
  console.log('Verified GitHub 0.7.4 → 0.8.0 → 0.8.1 → 0.8.2 → 0.8.3 → 0.8.4 → 0.8.5 → 0.8.6 → 0.9.0 → 0.9.1 → 0.9.2 → 0.9.3 → 0.9.4 and simulated production transition with signed feeds and arm64 DMGs. Production key rejected all test signatures.')
} finally {
  rmSync(scratch,{force:true,recursive:true})
}
