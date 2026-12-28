// Local validation only. Neither the package sources nor the registry checkout are edited.
import {execFileSync} from 'node:child_process'
import {generateKeyPairSync} from 'node:crypto'
import {mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from 'node:fs'
import {tmpdir} from 'node:os'
import {join, resolve} from 'node:path'
import {pathToFileURL} from 'node:url'
import assert from 'node:assert/strict'

const tools = 'cf142bb6c7416e5f115cbe1527864da27f04f035'
const revisions = {
  notes: '1c1923f3f2f416363ba06871fa4a8a6549639d0d8b32474a74d9d1bafd6fbed8',
  tasks: 'b185519e5f10cfbcbfe5325691494ff50ad3dd30e60367331b9098160b368302'
}
if (process.argv.length !== 4) throw new Error('Usage: node component-mirror.mjs <repos root> <new directory>')
const root = resolve(process.argv[2]), dest = resolve(process.argv[3])
const scratch = mkdtempSync(join(tmpdir(), 'aides-verified-components-'))
function exportFiles(repo, rev, files) {
  const dir = join(scratch, repo)
  mkdirSync(dir)
  const input = execFileSync('git', ['--no-replace-objects', '-C', join(root, repo), 'archive', rev, '--', ...files],
    {env: {...process.env, GIT_ALLOW_PROTOCOL:'file', GIT_NO_LAZY_FETCH:'1'}, maxBuffer:32*1024*1024})
  execFileSync('tar', ['-xf', '-', '-C', dir], {input})
  return dir
}
try {
  const src = exportFiles('components', tools, ['cli/lib','sdk','specifications','registry','package.json'])
  const load = file => import(pathToFileURL(join(src,file)).href)
  const {folder, pack} = await load('cli/lib/archive.mts')
  const {describe} = await load('registry/package.mts')
  const {signed} = await load('registry/sign.mts')
  const {privateKey, publicKey} = generateKeyPairSync('ed25519')
  const keyId = 'component-probe'
  const keys = {[keyId]:publicKey.export({type:'spki',format:'der'}).subarray(-32).toString('base64')}
  const now = Math.floor(Date.now()/1000)*1000
  const stamp = t => new Date(t).toISOString().replace('.000Z','Z')
  const entries = []
  mkdirSync(dest,{mode:0o700})
  for (const [id, commit] of Object.entries(revisions)) {
    const repo = exportFiles('comp-'+id, commit, ['component'])
    const zip = pack(folder(join(repo,'component')))
    const registration = JSON.parse(readFileSync(join(src,'registry/entries',id+'.json')))
    const entry = describe(zip, {...registration,commit}, 'publish')
    assert.equal(entry.id, id)
    const path = join(dest,'packages',id,entry.version)
    mkdirSync(path,{recursive:true})
    writeFileSync(join(path,entry.filename),zip)
    entries.push(entry)
    console.log(id, entry.version, commit, entry.digest)
  }
  const index = signed({schemaVersion:2,revision:1,issuedAt:stamp(now),expiresAt:stamp(now+86400000),entries},
    {keyId,privateKey,keys},now)
  writeFileSync(join(dest,'test-keyring.json'),JSON.stringify(keys))
  mkdirSync(join(dest,'v2'))
  writeFileSync(join(dest,'v2/index.json'),index)
} finally {
  rmSync(scratch,{recursive:true,force:true})
}
