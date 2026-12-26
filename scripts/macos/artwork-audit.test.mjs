import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import { test } from 'node:test'
import { audit } from './artwork-audit.mjs'
import { json, sha } from './artwork-seed-contract.mjs'

const publication = 'https://aides.dev/publication.json'
const catalog = 'https://registry.aides.dev/v2/index.json'
const record = {
  commit:'a'.repeat(40), center:{en:sha('en'),zh:sha('zh')}, content:sha('history'),
  registryV2:{schemaVersion:2,revision:1,digest:sha('registry')},
}
const signedRecord = value => json({...value,digest:sha(JSON.stringify(value))},2)
const reply = (body, type = 'application/json') => new Response(body, {headers:{'content-type':type}})

function options(init) {
  assert.equal(init.credentials,'omit')
  assert.equal(init.redirect,'error')
  assert.equal(init.cache,'no-store')
  assert(init.signal instanceof AbortSignal)
  assert.deepEqual(Object.keys(init.headers).sort(), ['Accept','Accept-Encoding'])
  assert.equal(init.method ?? 'GET','GET')
}

test('fixed official hosts, anonymous GETs and validation before asset fan-out', async () => {
  const urls = []
  await assert.rejects(audit(async (url,init) => {
    options(init)
    urls.push(url)
    if (url === publication) return reply(signedRecord(record))
    return reply(json({keyId:'test',payload:'',signature:''}))
  }), /Unknown catalog key/)
  assert.deepEqual(urls,[publication,catalog])
})

test('no redirects, invalid records, alternate URLs, oversized bodies or content sniffing', async () => {
  for (const response of [
    new Response(null,{status:302,headers:{location:'https://elsewhere.invalid/'}}),
    reply(signedRecord(record), 'text/html'),
    reply(Buffer.alloc(131073)), reply(json({...record,digest:sha('wrong')},2)),
    reply(signedRecord({...record,registryExpired:true})),
    reply(signedRecord({...record,artwork:'https://elsewhere.invalid/index.json'})),
    reply(signedRecord({...record,center:{en:'../../file',zh:sha('zh')}})),
  ]) {
    const urls = []
    await assert.rejects(audit(async url => { urls.push(url); return response }))
    assert.deepEqual(urls,[publication])
  }
})

test('release keeps offline checks mandatory and audits candidates without credentials', () => {
  const workflow = readFileSync(join(import.meta.dirname,'../../.github/workflows/release.yml'),'utf8')
  const section = workflow.slice(workflow.indexOf('- name: Verify bundled component artwork offline'),
    workflow.indexOf('- name: Verify old clients'))
  assert.match(section, /offline\s+run: node scripts\/macos\/artwork-seed.mjs verify-full\s+- name:/)
  assert.match(section, /continue-on-error: true\s+timeout-minutes: 5\s+run: node scripts\/macos\/artwork-audit.mjs\s*$/)
  assert.doesNotMatch(section, /secrets\.|token|env:|upload-artifact| sync /i)
})

// A real, unexpired signed catalog is required. Keep large, expiring inputs
// out of git. This transport is available only in the test process.
const {ARTWORK_REPLAY_PUBLIC:folder, ARTWORK_REPLAY_V2:v2, ARTWORK_REPLAY_PAIR:pair} = process.env
test('replay approved static output through every audit request', {skip:!folder}, async () => {
  const seed = pair ? join(pair,'ComponentArtworkSeed') : undefined
  const lock = pair ? join(pair,'artwork-seed-lock.json') : join(import.meta.dirname,'artwork-seed-lock.json')
  const before = readFileSync(lock)
  assert.equal(sha(readFileSync(join(folder,'publication.json'))), JSON.parse(before).publication.sha256)
  async function replay(change) {
    const calls = new Map()
    let active = 0, peak = 0
    const comparison = await audit(async (url,init) => {
      options(init)
      assert(url === catalog || url.startsWith('https://aides.dev/'))
      const file = url === catalog ? v2 : join(folder,new URL(url).pathname)
      const count = 1 + (calls.get(url) ?? 0)
      calls.set(url,count)
      peak = Math.max(peak,++active)
      await new Promise(resolve => setImmediate(resolve))
      --active
      const bytes = readFileSync(file)
      const type = file.endsWith('.png') ? 'image/png' : file.endsWith('.webp') ? 'image/webp' : 'application/json'
      return reply(change?.(url,bytes,count) ?? bytes,type)
    },seed,lock)
    assert(peak <= 6)
    for (const [url,n] of calls) assert.equal(n, [publication,catalog].includes(url) ? 2 : 1)
    return comparison
  }
  const result = await replay()
  assert(result.sameIndexes)
  assert.deepEqual(result.reviewed,result.observed)
  for (const key of ['added','removed','changed','addedFiles','removedFiles']) assert.deepEqual(result[key],[])
  console.log(JSON.stringify(result))
  for (const mutable of [publication,catalog]) {
    await assert.rejects(replay((url,_,n) => url === mutable && n === 2 ? Buffer.from('{}') : undefined), /Digest mismatch/)
  }
  for (const extension of result.observed.artwork ? ['.png','.webp'] : ['.png']) {
    await assert.rejects(replay(url => url.endsWith(extension) ? Buffer.from('wrong') : undefined), /Digest mismatch/)
  }
  assert.deepEqual(readFileSync(lock),before)
})
