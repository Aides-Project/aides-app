import { test } from 'node:test'
import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { copyFileSync, readdirSync, symlinkSync, mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, existsSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join, resolve } from 'node:path'
import { sha } from './artifacts.mjs'

const scripts=resolve(import.meta.dirname,'..')
const path='/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin'
const run=(file,args,env,cwd)=>spawnSync('bash',[join(scripts,file),...args],{
  cwd,env:{PATH:path,...env},encoding:'utf8'
})

test('a missing signing identity, changed key or disabled notarization cannot start a production build',()=>{
  const args=['Aides-Project/aides-app','0.9.1','26','/no-test-products']
  const fake={
    AIDES_UPDATE_PUBLIC_KEY:'coNeb5xea8czBpJQH8QKpH24RrR60wJlcLfPEjySKss=',
    AIDES_CODESIGN_IDENTITY:'Developer ID Application: Test',
    AIDES_NOTARIZE:'1',AIDES_SPARKLE_PRIVATE_KEY:'test-secret',AIDES_DEVELOPER_ID_P12:'test-secret',
    AIDES_DEVELOPER_ID_PASSWORD:'test-secret',AIDES_NOTARY_P8:'test-secret',
    AIDES_NOTARY_KEY_ID:'test-secret',AIDES_NOTARY_ISSUER:'test-secret'
  }
  for (const patch of [{AIDES_NOTARIZE:'0'},{AIDES_CODESIGN_IDENTITY:'-'},{AIDES_UPDATE_PUBLIC_KEY:'different'},
    {AIDES_NOTARY_P8:''},{AIDES_DEVELOPER_ID_PASSWORD:''},{AIDES_SPARKLE_PRIVATE_KEY:''}]) {
    const result=run('release.sh',args,{...fake,...patch})
    assert.equal(result.status,1)
    assert.match(result.stderr,/Production requires|configuration is missing/)
    assert.doesNotMatch(result.stdout+result.stderr,/test-secret/)
  }
  for (const tag of ['0.9.1','v0.9.1']) {
    const stale=run('release.sh',[args[0],tag,'25',args[3]],fake)
    assert.equal(stale.status,64)
    assert.match(stale.stderr,/newer than 0\.9\.0/)
  }
  const accepted=run('release.sh',args,fake)
  assert.equal(accepted.status,1)
  assert.match(accepted.stderr,/Missing tested release products/)
})

test('a delivery-only retry restores exactly the approved artifact from its run',t=>{
  const scratch=mkdtempSync(join(tmpdir(),'aides-macos-artifact-'))
  t.after(()=>rmSync(scratch,{recursive:true,force:true}))
  const bin=join(scratch,'bin')
  mkdirSync(bin)
  // Only the two read calls below exist in this fake CLI.
  writeFileSync(join(bin,'gh'),`#!/bin/bash
set -eu
[[ "$1" == api ]] || exit 75
case "$2" in
  'repos/Aides-Project/aides-app/actions/runs/42/artifacts?name=macos-signed-42') cat "$RUNNER_TEMP/metadata.json" ;;
  'repos/Aides-Project/aides-app/actions/artifacts/55/zip') cat "$RUNNER_TEMP/package.zip" ;;
  *) exit 75 ;;
esac
`,{mode:0o755})
  const dmg='Aides-0.6.0-arm64.dmg'
  const files={[dmg]:'fixture','appcast.xml':'signed test feed','release.json':'{}',
    'SHA256SUMS.txt':sha('fixture')+'  '+dmg+'\n'}
  for (const [file,data] of Object.entries(files)) writeFileSync(join(scratch,file),data)
  execFileSync('zip',['-q','package.zip',...Object.keys(files)],{cwd:scratch,env:{PATH:path}})
  const approved=readFileSync(join(scratch,'package.zip'))
  const digest='sha256:'+sha(approved)
  const commit='0'.repeat(40)
  const env={PATH:bin+':'+path,RUNNER_TEMP:scratch,GITHUB_REPOSITORY_ID:'1467282281',
    GITHUB_REPOSITORY:'Aides-Project/aides-app',GITHUB_RUN_ID:'42',GITHUB_REF_NAME:'v0.6.0',GITHUB_SHA:commit}
  const artifact={id:55,digest,name:'macos-signed-42',expired:false,
    workflow_run:{id:42,repository_id:1467282281,head_sha:commit}}
  function restore(override={}) {
    writeFileSync(join(scratch,'metadata.json'),JSON.stringify({artifacts:[{...artifact,...override}]}))
    return run('restore-release.sh',[],env,scratch)
  }
  for (const patch of [{expired:true},{workflow_run:{...artifact.workflow_run,id:43}},
    {workflow_run:{...artifact.workflow_run,head_sha:'1'.repeat(40)}},{digest:digest.slice(7)},{digest:'sha256:'+'0'.repeat(64)}]) {
    assert.notEqual(restore(patch).status,0)
    assert.equal(existsSync(join(scratch,'dist')),false)
  }
  const foreign=123
  env.GITHUB_REPOSITORY_ID=String(foreign)
  assert.notEqual(restore({workflow_run:{...artifact.workflow_run,repository_id:foreign}}).status,0)
  env.GITHUB_REPOSITORY_ID='1467282281'
  writeFileSync(join(scratch,'extra'),'unapproved')
  execFileSync('zip',['-q','package.zip','extra'],{cwd:scratch,env:{PATH:path}})
  assert.notEqual(restore({digest:'sha256:'+sha(readFileSync(join(scratch,'package.zip')))}).status,0)
  assert.equal(existsSync(join(scratch,'dist')),false)
  writeFileSync(join(scratch,'package.zip'),approved)
  const result=restore()
  assert.equal(result.status,0,result.stderr)
  for (const [file,value] of Object.entries(files)) assert.equal(readFileSync(join(scratch,'dist',file),'utf8'),value)
  assert.notEqual(restore().status,0)
})

test('GitHub signing requires the existing Sparkle pair and only accepts 0.9.1 after build 25',()=>{
  const env={AIDES_RELEASE_CHANNEL:'github',AIDES_UPDATE_PUBLIC_KEY:'coNeb5xea8czBpJQH8QKpH24RrR60wJlcLfPEjySKss=',
    AIDES_SPARKLE_PRIVATE_KEY:'test-secret'}
  const check=(tag,build,patch={})=>run('release.sh',['Aides-Project/aides-app',tag,build,'/no-test-products'],{...env,...patch})
  for (const tag of ['0.9.1','v0.9.1']) assert.match(check(tag,'26').stderr,/Missing tested release products/)
  for (const result of [check('0.9.0','26'),check('0.9.1','25'),check('0.9.2','26'),check('0.9.1','26',{AIDES_UPDATE_PUBLIC_KEY:'changed'}),
    check('0.9.1','26',{AIDES_SPARKLE_PRIVATE_KEY:''})]) {
    assert.equal(result.status,1)
    assert.doesNotMatch(result.stderr,/Missing tested release products|test-secret/)
  }
})

test('the updater must be linked even when CI contains a Sparkle framework', {
  skip: process.platform !== 'darwin'
}, t=>{
  const scratch=mkdtempSync(join(tmpdir(),'aides-link-'))
  t.after(()=>rmSync(scratch,{recursive:true,force:true}))
  const env={PATH:path,TMPDIR:scratch}
  const compile=(args,code)=>execFileSync('xcrun',['clang','-x','c',...args,'-'],{env,cwd:scratch,input:code})
  const installName='@rpath/Sparkle.framework/Versions/B/Sparkle'
  compile(['-dynamiclib','-install_name',installName,'-o','libStub.dylib'],'void test(void){}')
  compile(['-o','linked','-L.','-lStub'],'void test(void); int main(){test();return 0;}')
  compile(['-o','unlinked'],'int main(){return 0;}')
  const check=name=>run('verify-sparkle-link.sh',[join(scratch,name)],env,scratch)
  assert.equal(check('linked').status,0)
  assert.match(check('unlinked').stderr,/must link Sparkle/)
  assert.notEqual(check('absent').status,0)
})

test('the signed canvas helper is pinned, unentitled and self-tested without the packaging environment', {
  skip: process.platform !== 'darwin'
}, t=>{
  const dir=mkdtempSync(join(tmpdir(),'aides-canvas-'))
  t.after(()=>rmSync(dir,{recursive:true,force:true}))
  const env={PATH:path,TMPDIR:dir,AIDES_CANVAS_TEST_TOKEN:'fixture'}
  const contents=join(dir,'Aides Preview.app/Contents')
  const plist=join(contents,'Info.plist')
  const runner=join(contents,'Helpers/AidesCanvasRunner')
  const identifier='org.typogalaxy.aides.canvas-runner'
  const source=join(dir,'runner')
  const compile=(output,result)=>execFileSync('xcrun',['clang','-x','c','-o',output,'-'],{env,cwd:dir,input:`
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    int main(int argc, char **argv) {
      if (argc != 2 || strcmp(argv[1], "--self-test") || getenv("AIDES_CANVAS_TEST_TOKEN")) return 1;
      puts("OK"); return ${result};
    }`})
  mkdirSync(contents,{recursive:true})
  execFileSync('plutil',['-create','xml1',plist],{env})
  compile(source,0)
  const sign=()=>run('canvas-runner.sh',['sign',contents,source,'--sign','-'],env,dir)
  const check=()=>run('canvas-runner.sh',['verify',contents],env,dir)
  const resign=(name,...args)=>execFileSync('codesign',['-fs','-','-i',name,...args,runner],{env,stdio:'pipe'})
  const pin=()=>{
    const info=spawnSync('codesign',['-dv','--verbose=4',runner],{env,encoding:'utf8'})
    const hash=info.stderr.match(/^CDHash=([0-9a-f]{40})$/m)[1]
    execFileSync('plutil',['-replace','AidesCanvasRunnerCDHash','-string',hash,plist],{env})
    execFileSync('plutil',['-replace','AidesCanvasRunnerSHA256','-string',sha(readFileSync(runner)),plist],{env})
  }
  assert.notEqual(check().status,0)
  const signed=sign()
  assert.equal(signed.status,0,signed.stderr)
  const valid=check()
  assert.equal(valid.status,0,valid.stderr)
  assert.notEqual(sign().status,0)
  resign('org.typogalaxy.aides.different')
  pin()
  assert.notEqual(check().status,0)
  const grants=join(dir,'entitlements.plist')
  execFileSync('plutil',['-create','xml1',grants],{env})
  execFileSync('plutil',['-insert','fixture','-bool','YES',grants],{env})
  resign(identifier,'--entitlements',grants)
  pin()
  assert.match(check().stderr,/must not have entitlements/)
  compile(runner,1)
  resign(identifier)
  assert.match(check().stderr,/CDHash mismatch/)
  pin()
  assert.match(check().stderr,/isolation check failed/)
  rmSync(runner)
  assert.notEqual(check().status,0)
})

test('release staging compacts only native copies and accepts restored signed products', {
  skip: process.platform !== 'darwin' || process.arch !== 'arm64'
}, t=>{
  const dir=mkdtempSync(join(tmpdir(),'aides binaries-'))
  t.after(()=>rmSync(dir,{recursive:true,force:true}))
  const env={PATH:path,TMPDIR:dir}
  const products=join(dir,'raw'), staged=join(dir,'staged'), restored=join(dir,'restored')
  const names=['AidesDesktop','AidesServer','AidesComponentRunner','AidesCanvasRunner','AidesFormatRunner']
  const exec=(file,...args)=>execFileSync(file,args,{env,cwd:dir,stdio:'pipe',encoding:'utf8'})
  const stage=(src,dest)=>run('stage-executables.sh',[src,dest],env,dir)
  const digest=base=>names.map(name=>sha(readFileSync(join(base,name))))
  mkdirSync(products)
  const helper=join(products,names[0])
  writeFileSync(join(dir,'entry.c'),'static int local_symbol(void) { return 42; }\nint main(void) { return local_symbol()!=42; }\n')
  exec('xcrun','clang','-g','entry.c','-o',helper)
  for(const name of names.slice(1)) copyFileSync(helper,join(products,name))
  writeFileSync(join(products,'AidesOffice'),'not a native input')
  const original=digest(products)
  const first=stage(products,staged)
  assert.equal(first.status,0,first.stderr)
  assert.deepEqual(readdirSync(staged).sort(),[...names].sort())
  assert.deepEqual(digest(products),original)
  assert.match(exec('nm',helper),/local_symbol/)
  for (const name of names) {
    const file=join(staged,name)
    assert.doesNotMatch(exec('nm',file),/local_symbol/)
    exec('codesign','-fs','-',file)
    exec(file)
  }
  const signed=digest(staged)
  const second=stage(staged,restored)
  assert.equal(second.status,0,second.stderr)
  assert.deepEqual(digest(staged),signed)
  assert.notEqual(stage(restored,staged).status,0)
  assert.deepEqual(digest(staged),signed)
  for (const name of names) {
    const file=join(restored,name)
    exec('codesign','-fs','-',file)
    exec(file)
  }
  const canvas=join(products,'AidesCanvasRunner')
  rmSync(canvas)
  symlinkSync(helper,canvas)
  assert.notEqual(stage(products,join(dir,'link')).status,0)
  rmSync(canvas)
  writeFileSync(canvas,'invalid',{mode:0o755})
  assert.notEqual(stage(products,join(dir,'invalid')).status,0)
  assert.equal(sha(readFileSync(helper)),original[0])
})
