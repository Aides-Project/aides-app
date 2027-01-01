import assert from 'node:assert/strict'
import { execFileSync, spawnSync } from 'node:child_process'
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve } from 'node:path'
import { test } from 'node:test'
import { fixtureDMG } from './fixture-dmg.mjs'
import { sha } from './artifacts.mjs'

const mac = { skip: process.platform !== 'darwin' }
const scripts = resolve(import.meta.dirname,'..')
const desktop = resolve(scripts,'../../Sources/AidesDesktop')
const seed = 'ComponentArtworkSeed'
const bundled = 'Resources/Aides_AidesDesktop.bundle/Contents/Resources'

// Exercise the shipped /bin/bash. Bash 3.2's set -e can ignore a failed standalone [[ ... ]].
function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(),'aides-guards-'))
  t.after(()=>rmSync(dir,{recursive:true,force:true}))
  function write(file,text='fixture',mode=0o644) {
    mkdirSync(dirname(join(dir,file)),{recursive:true})
    writeFileSync(join(dir,file),text,{mode})
  }
  const stub = (name,script=':') => write('bin/'+name,'#!/bin/bash\nset -eu\n'+script+'\n',0o755)
  stub('node','exec "$FIXTURE_NODE" "$@"')
  const run = (file,args,env={}) => spawnSync('/bin/bash',[join(scripts,file),...args],{
    cwd:dir,encoding:'utf8',env:{FIXTURE_NODE:process.execPath,PATH:dir+'/bin:/usr/bin:/bin:/usr/sbin:/sbin',TMPDIR:dir,HOME:dir,...env}
  })
  return { dir,write,stub,run }
}

test('only stalled test images retry, with a new output path and a strict limit',mac,async t=>{
  const {dir,stub}=fixture(t)
  const prior=process.env.PATH
  process.env.PATH=join(dir,'bin')+':'+prior
  t.after(()=>{process.env.PATH=prior})
  const attempts=join(dir,'attempts')
  const source=join(dir,'image')
  mkdirSync(source)
  const run=()=>fixtureDMG(dir,source,'0.9.3',{timeoutMs:1800})
  stub('hdiutil',`[[ $# = 10 && $1 = create && $4 = -srcfolder && $5 = "${source}" && $6 = -format && $7 = ULMO && $8 = -size ]] || exit 2
    shift 9
    if [[ ! -f "${attempts}" ]]; then echo "$1" > "${attempts}"; exec sleep 15; fi
    echo "$1" >> "${attempts}"
    echo complete > "$1"`)
  const {file}=await run()
  const paths=readFileSync(attempts,'utf8').trim().split('\n')
  assert.equal(paths.length,2)
  assert.notEqual(paths[0],paths[1])
  assert.equal(paths[1],file)
  assert.equal(readFileSync(file,'utf8').trim(),'complete')
  stub('hdiutil',`echo failed >> "${attempts}"; exit 23`)
  await assert.rejects(run(),/failed: 23/)
  stub('hdiutil',`echo stalled >> "${attempts}"; sleep 10`)
  await assert.rejects(run(),/timed out twice/)
  assert.deepEqual(readFileSync(attempts,'utf8').trim().split('\n').slice(2),['failed','stalled','stalled'])
})

test('image creation preserves existing outputs and never retries a failed release',mac,t=>{
  const {dir,write,stub,run}=fixture(t)
  write('image folder/Aides.app/payload')
  write('existing.dmg','previous')
  symlinkSync('missing.dmg',join(dir,'link.dmg'))
  stub('hdiutil','echo called >> attempts; exit 23')
  const create=name=>run('create-dmg.sh',['image folder',name])
  for(const name of ['existing.dmg','link.dmg','wrong.zip']) assert.equal(create(name).status,64)
  assert.equal(readFileSync(join(dir,'existing.dmg'),'utf8'),'previous')
  assert.equal(existsSync(join(dir,'attempts')),false)
  assert.equal(create('new.dmg').status,23)
  assert.equal(readFileSync(join(dir,'attempts'),'utf8'),'called\n')
})

const canvas = '#!/bin/bash\necho OK\n'

function copyDesktop(resources) {
  const source=join(desktop,'Resources')
  mkdirSync(resources,{recursive:true})
  for (const entry of readdirSync(source,{recursive:true,withFileTypes:true})) {
    if (entry.isFile()) cpSync(join(entry.parentPath,entry.name),join(resources,entry.name))
  }
  cpSync(join(desktop,seed),join(resources,seed),{recursive:true})
}

function image(t) {
  const scratch = fixture(t)
  const {dir,write,stub} = scratch
  const contents = 'Aides.app/Contents'
  stub('hdiutil',`case "$1" in
    attach) ln -s "$TMPDIR/Aides.app" "$5/Aides.app" ;;
    detach) rm -f "$2/Aides.app" ;;
    *) exit 70 ;;
  esac`)
  stub('otool','echo @rpath/Sparkle.framework/Versions/B/Sparkle')
  stub('codesign',`if [[ "$1" == -dv ]]; then
    echo "Authority=Developer ID Application: Fixture"
    echo "TeamIdentifier=$TEAM"
    echo "Timestamp=fixture"
    echo "Signature=adhoc"
    echo "CDHash=${'1'.repeat(40)}"
  fi`)
  stub('lipo','echo "$ARCH"')
  write(contents+'/Helpers/AidesCanvasRunner',canvas,0o755)
  write(contents+'/Helpers/AidesServer','#!/bin/bash\necho "$VERSION"\n',0o755)
  for (const file of ['MacOS/AidesDesktop','Helpers/AidesComponentRunner','Helpers/AidesFormatRunner',
    'Frameworks/Sparkle.framework/stub','Resources/mlx.metallib','Resources/swift-transformers_Hub.bundle/stub']) {
    write(contents+'/'+file)
  }
  copyDesktop(join(dir,contents,bundled))
  return {...scratch,contents}
}

test('both desktop bundle layouts require every translation in the active resource directory',mac,t=>{
  const {dir,run} = fixture(t)
  const source = join(desktop,'Resources')
  const name = 'Language.en.json'
  for (const nested of [false,true]) {
    const bundle = join(dir,nested ? 'mac.bundle' : 'flat.bundle')
    const resources = nested ? join(bundle,'Contents/Resources') : bundle
    copyDesktop(resources)
    const verify = () => run('verify-desktop-resources.sh',[bundle])
    const valid = verify()
    assert.equal(valid.status,0,valid.stderr)
    assert.match(valid.stdout,/Verified artwork seed/)
    const unexpected = join(resources,'Language.pt-QM.json')
    writeFileSync(unexpected,'{}')
    assert.equal(verify().status,1)
    rmSync(unexpected)
    if (nested) {
      cpSync(join(source,name),join(bundle,name))
      assert.equal(verify().status,1)
      rmSync(join(bundle,name))
    }
    writeFileSync(join(resources,name),'{}')
    assert.equal(verify().status,1)
    rmSync(join(resources,name))
    assert.equal(verify().status,1)
  }
})

test('both layouts reject extra, missing, mismatched and linked artwork before signing',mac,t=>{
  const {dir,run} = fixture(t)
  for (const nested of [false,true]) {
    const bundle = join(dir,nested ? 'mac.bundle' : 'flat.bundle')
    const resources = nested ? join(bundle,'Contents/Resources') : bundle
    copyDesktop(resources)
    const reject = () => {
      const result = run('verify-desktop-resources.sh',[bundle])
      assert.equal(result.status,1,result.stderr)
    }
    const root = join(resources,seed)
    const extra = join(root,'.unexpected')
    writeFileSync(extra,'')
    reject()
    rmSync(extra)
    const name = readdirSync(join(root,'assets')).find(name=>name.endsWith('.png'))
    // A fully withdrawn catalog still has required indexes, but no images.
    const relative = name ? join('assets',name) : 'en.json'
    const file = join(root,relative)
    const data = readFileSync(file)
    data[name ? 19 : 0] ^= 1 // IHDR width or JSON, same file length
    writeFileSync(file,data)
    reject()
    rmSync(file)
    reject()
    symlinkSync(join(desktop,seed,relative),file)
    reject()
    rmSync(root,{recursive:true})
    symlinkSync(join(desktop,seed),root)
    reject()
    rmSync(root)
    if (nested) {
      cpSync(join(desktop,seed),root,{recursive:true})
      assert.equal(run('verify-desktop-resources.sh',[bundle]).status,0)
      cpSync(join(desktop,seed),join(bundle,seed),{recursive:true})
      reject()
    }
  }
})

test('release verification stops before recording any mismatched mounted inputs',mac,t=>{
  const {dir,write,stub,run,contents} = image(t)
  for (const tool of ['xcrun','spctl']) stub(tool)
  stub('python3','if [[ "$2" != */privacy.py ]]; then exec /usr/bin/python3 "$@"; fi')
  stub('node',`if [[ "$1" == */deliver/record.mjs ]]; then echo recorded
    else exec "$FIXTURE_NODE" "$@"; fi`)
  const resources = contents+'/Resources/'
  for (const file of ['Aides.txt','AidesOffice/OpenXML-LICENSE.txt','AidesOffice/LICENSE.TXT',
    'quickjs/LICENSE','mlx-swift-lm/LICENSE','Sparkle/LICENSE']) write(resources+'Licenses/'+file)
  const dmg = 'Aides-0.9.3-arm64.dmg'
  write(dmg)
  const plist = {
    AidesCanvasRunnerSHA256:sha(canvas),AidesCanvasRunnerCDHash:'1'.repeat(40),
    CFBundleIdentifier:'org.typogalaxy.aides',CFBundleExecutable:'AidesDesktop',
    CFBundleShortVersionString:'0.9.3',CFBundleVersion:'28',LSMinimumSystemVersion:'15.0',
    CFBundleURLTypes:[{CFBundleURLSchemes:['aides']}],SUFeedURL:'https://download.aides.dev/macos/appcast.xml',
    SUPublicEDKey:'coNeb5xea8czBpJQH8QKpH24RrR60wJlcLfPEjySKss=',SUVerifyUpdateBeforeExtraction:true,
    SURequireSignedFeed:true,SUEnableAutomaticChecks:true,SUAllowsAutomaticUpdates:false
  }
  function verify(patch={},env={},file=dmg) {
    write(contents+'/Info.plist',JSON.stringify({...plist,...patch}))
    return run('verify-release.sh',[file,'v0.9.3','28','--record'],{
      TEAM:'0123456789',ARCH:'arm64',VERSION:'0.9.3',...env
    })
  }
  const valid = verify()
  assert.equal(valid.status,0,valid.stderr)
  assert.match(valid.stdout,/recorded/)
  function reject(result,label) {
    assert.equal(result.status,1,label+' '+result.stderr)
    assert.doesNotMatch(result.stdout,/recorded|Verified signing/,label)
  }
  reject(verify({}, {}, 'other.dmg'),'filename')
  reject(verify({}, {AIDES_RELEASE_CHANNEL:'github'}),'channel')
  for (const [key,value] of Object.entries(plist)) {
    reject(verify({[key]:typeof value==='boolean' ? !value : 'wrong'}),key)
  }
  for (const env of [{TEAM:'INVALID'},{ARCH:'x86_64'},{VERSION:'0.8.0'}]) reject(verify({},env),JSON.stringify(env))
  const index = join(dir,contents,bundled,seed,'zh.json')
  writeFileSync(index,'{}')
  reject(verify(),'mismatched mounted artwork')
  cpSync(join(desktop,seed,'zh.json'),index)
  write(resources+'mlx.metallib','')
  reject(verify(),'empty Metal library')
  write(resources+'mlx.metallib')
  rmSync(join(dir,resources,'Licenses/quickjs/LICENSE'))
  reject(verify(),'missing notice')
})

test('appcast refuses a missing verification tool before invoking the signer',mac,t=>{
  const {dir,write,run} = fixture(t)
  const dmg = 'Aides-0.9.3-arm64.dmg'
  const bin = 'artifacts/sparkle/Sparkle/bin/'
  const archive = join(dir,dmg)
  write(dmg)
  write(bin+'generate_appcast',`#!/bin/bash
echo generated
for stage do :; done
cat >/dev/null
echo '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item><enclosure url="https://download.aides.dev/macos/0.9.3/${dmg}" sparkle:edSignature="fixture"/></item></channel></rss>' > "$stage/appcast.xml"
`,0o755)
  const generate = () => run('appcast.sh',[archive,'Aides-Project/aides-app','0.9.3'],{
    AIDES_PACKAGE_SWIFTPM_DIR:dir,AIDES_SPARKLE_PRIVATE_KEY:'fixture'
  })
  const missing = generate()
  assert.equal(missing.status,1,missing.stderr)
  assert.doesNotMatch(missing.stdout,/generated/)
  assert.equal(existsSync(join(dir,'appcast.xml')),false)
  write(bin+'sign_update','#!/bin/bash\ncat >/dev/null\n',0o755)
  const valid = generate()
  assert.equal(valid.status,0,valid.stderr)
  assert.equal(existsSync(join(dir,'appcast.xml')),true)
})

test('CI restore requests a rebuild instead of reusing mismatched or stale products',mac,t=>{
  const {dir,write,stub,run,contents} = image(t)
  const commit = '0'.repeat(40), repository = {id:1467282281}
  write('run.json',JSON.stringify({workflow_runs:[{id:42,path:'.github/workflows/ci.yml',event:'push',
    repository,head_repository:repository,head_branch:'main',head_sha:commit,status:'completed',conclusion:'success'}]}))
  stub('gh',`case "$2" in
    */workflows/ci.yml/runs*) cat "$TMPDIR/run.json" ;;
    */runs/42/artifacts*) cat "$TMPDIR/artifact.json" ;;
    */artifacts/55/zip) cat "$TMPDIR/image.zip" ;;
    *) exit 75 ;;
  esac`)
  const destination = join(dir,'products')
  const dmg = 'Aides-0.9.3-arm64-development.dmg'
  function archive(filename) {
    write(filename)
    rmSync(join(dir,'image.zip'),{force:true})
    execFileSync('zip',['-q','image.zip',filename],{cwd:dir})
    const digest = 'sha256:'+sha(readFileSync(join(dir,'image.zip')))
    write('artifact.json',JSON.stringify({artifacts:[{name:'macOS-development',id:55,digest,
      expired:false,workflow_run:{id:42,head_sha:commit}}]}))
  }
  function restore(version='0.9.3',server='0.9.3') {
    write(contents+'/Info.plist',JSON.stringify({CFBundleShortVersionString:version,AidesCanvasRunnerSHA256:sha(canvas),AidesCanvasRunnerCDHash:'1'.repeat(40)}))
    return run('restore-ci-products.sh',[destination],{RUNNER_TEMP:dir,DEFAULT_BRANCH:'main',
      GITHUB_SHA:commit,GITHUB_REPOSITORY_ID:String(repository.id),GITHUB_REF_NAME:'v0.9.3',
      GITHUB_REPOSITORY:'Aides-Project/aides-app',VERSION:server,ARCH:'arm64',TEAM:'0123456789'})
  }
  function reject(...versions) {
    const result = restore(...versions)
    assert.equal(result.status,1,result.stderr)
    assert.equal(existsSync(destination),false)
  }
  archive('unexpected.dmg')
  reject()
  archive(dmg)
  reject('0.8.0')
  reject('0.9.3','0.8.0')
  write(contents+'/Resources/mlx.metallib','')
  reject()
  write(contents+'/Resources/mlx.metallib')
  const helper = contents+'/Helpers/AidesCanvasRunner'
  write(helper,'#!/bin/bash\necho changed\n')
  reject()
  rmSync(join(dir,helper))
  reject()
  write(helper,canvas,0o755)
  const extra=join(dir,contents,bundled,'Unexpected.js')
  writeFileSync(extra,'unexpected')
  reject()
  rmSync(extra)
  const mapping = join(dir,contents,bundled,seed,'artwork.json')
  writeFileSync(mapping,'{}')
  reject()
  cpSync(join(desktop,seed,'artwork.json'),mapping)
  const valid = restore()
  assert.equal(valid.status,0,valid.stderr)
  assert.equal(existsSync(join(destination,'AidesServer')),true)
  assert.equal(readFileSync(join(destination,'AidesCanvasRunner'),'utf8'),canvas)
  assert.equal(restore().status,1)
  assert.equal(existsSync(join(destination,'products')),false)
})

test('Office build rejects a wrong host or SDK before restore',mac,t=>{
  const {dir,write,stub,run} = fixture(t)
  stub('uname','echo "$ARCH"')
  stub('curl','echo unexpected-download; exit 70')
  stub('codesign')
  stub('lipo')
  stub('dotnet',`case "$1" in
    --version)
      if [[ -f "$TMPDIR/probed" ]]; then echo "$SDK"
      else touch "$TMPDIR/probed"; echo 10.0.405; fi ;;
    restore) echo restored ;;
    publish) mkdir -p "$6"; echo helper > "$6/AidesOffice" ;;
    *) exit 70 ;;
  esac`)
  const runtime = 'packages/microsoft.netcore.app.runtime.osx-arm64/10.0.16/'
  write(runtime+'LICENSE.TXT')
  write(runtime+'THIRD-PARTY-NOTICES.TXT')
  write('packages/system.io.packaging/10.0.2/THIRD-PARTY-NOTICES.TXT')
  const build = (ARCH,SDK)=>run('build-office.sh',[join(dir,'products')],{
    ARCH,SDK,NUGET_PACKAGES:join(dir,'packages')
  })
  for (const result of [build('x86_64','10.0.405'),build('arm64','10.0.404')]) {
    assert.equal(result.status,1,result.stderr)
    assert.doesNotMatch(result.stdout,/restored|unexpected-download/)
  }
  const valid = build('arm64','10.0.405')
  assert.equal(valid.status,0,valid.stderr)
  assert.equal(existsSync(join(dir,'products/AidesOffice')),true)
})

test('optional VM packaging refuses symlinked assets before copying them',mac,t=>{
  const {dir,write,stub,run} = fixture(t)
  stub('uname','echo arm64')
  stub('sw_vers','echo 26.0')
  stub('swift','echo "$TMPDIR"')
  stub('codesign')
  stub('python3','echo checked')
  write('AidesLinuxVM')
  write('target')
  write('assets/init.tgz')
  write('assets/alpine.tgz')
  symlinkSync(join(dir,'target'),join(dir,'assets/kernel'))
  mkdirSync(join(dir,'Helpers'))
  const install = ()=>run('install-linux-vm.sh',[dir,'-'],{
    AIDES_LINUX_VM_ASSETS:join(dir,'assets'),AIDES_LINUX_VM_SWIFTPM_DIR:dir
  })
  const refused = install()
  assert.equal(refused.status,1,refused.stderr)
  assert.equal(existsSync(join(dir,'Resources/LinuxVM/kernel')),false)
  rmSync(join(dir,'assets/kernel'))
  write('assets/kernel')
  const valid = install()
  assert.equal(valid.status,0,valid.stderr)
  assert.match(valid.stdout,/checked/)
})

test('renderer code and licenses must match this checkout with no shadow or external scripts',mac,t=>{
  const {dir,write}=fixture(t)
  const script='scripts/macos/verify-desktop-resources.sh'
  write(script,readFileSync(join(scripts,'verify-desktop-resources.sh')))
  write('scripts/localization/validate.py',readFileSync(join(scripts,'../localization/validate.py')))
  for (const folder of ['Sources/AidesDesktop/Resources','test.bundle/Contents/Resources']) {
    write(folder+'/Language.en.json',JSON.stringify({name:'English',messages:{Ready:'Ready'},errors:{}}))
  }
  const bundle=join(dir,'test.bundle')
  const verify=()=>spawnSync('/bin/bash',[join(dir,script),bundle],{encoding:'utf8'})
  for (const name of ['Draw.js','Canvas.wasm','Three-License.txt']) {
    write('Sources/AidesDesktop/Resources/Canvas/'+name)
    write('test.bundle/Contents/Resources/'+name)
  }
  symlinkSync(join(scripts,'artwork-seed.mjs'),join(dir,'scripts/macos/artwork-seed.mjs'))
  cpSync(join(desktop,seed),join(bundle,'Contents/Resources',seed),{recursive:true})
  const valid=verify()
  assert.equal(valid.status,0,valid.stderr)
  assert.match(valid.stdout,/Verified artwork seed/)
  for (const name of ['Draw.js','Canvas.wasm','Three-License.txt']) {
    const path=join(bundle,'Contents/Resources',name)
    writeFileSync(path,'changed')
    assert.equal(verify().status,1)
    rmSync(path)
    assert.equal(verify().status,1)
    symlinkSync(join(dir,'Sources/AidesDesktop/Resources/Canvas',name),path)
    assert.equal(verify().status,1)
    rmSync(path)
    writeFileSync(path,'fixture')
  }
  write('test.bundle/Draw.js')
  assert.equal(verify().status,1)
})
