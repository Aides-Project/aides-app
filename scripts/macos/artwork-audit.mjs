// Public, read-only comparison. Never use a network result as the approved seed.
import assert from 'node:assert/strict'
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { read } from './deliver/downloads.mjs'
import { detailReference, history, parse, selection, sha, slim } from './artwork-seed-contract.mjs'
import { compareCandidate, isMain, readPublication, signedCatalog } from './artwork-seed.mjs'

const site = 'https://aides.dev'
const registry = 'https://registry.aides.dev/v2/index.json'
const centerRoot = '/component-center/v1'
const artRoot = '/component-artwork/v1'
const MiB = 1024 * 1024

// URLs come only from fixed paths and validated digest names. Production has
// no endpoint, key, input file or clock override. Tests replay the transport.
export async function audit(request = fetch, seed, lock) {
  const stage = mkdtempSync(join(tmpdir(), 'aides-artwork-audit-'))
  const folder = join(stage, 'public'), catalog = join(stage, 'registry.json')
  const deadline = AbortSignal.timeout(180000)
  const stop = new AbortController()
  async function get(url, limit, expected) {
    const signal = AbortSignal.any([stop.signal, deadline, AbortSignal.timeout(20000)])
    const type = url.endsWith('.png') ? 'image/png' : url.endsWith('.webp') ? 'image/webp' : 'application/json'
    const response = await request(url, {
      redirect:'error', credentials:'omit', cache:'no-store', signal,
      headers:{Accept:type, 'Accept-Encoding':'identity'},
    })
    assert(response.status === 200 && !response.redirected && (!response.url || response.url === url),
      'Invalid response for ' + url)
    assert.equal(response.headers.get('content-type')?.split(';')[0].trim().toLowerCase(), type,
      'Invalid media type for ' + url)
    const bytes = await read(response, limit)
    signal.throwIfAborted()
    if (expected) assert.equal(sha(bytes), expected, 'Digest mismatch at ' + url)
    return bytes
  }
  async function save(path, limit, digest) {
    const data = await get(site + path, limit, digest)
    writeFileSync(join(folder, path), data, {flag:'wx'})
    return data
  }
  try {
    mkdirSync(folder)
    const record = await save('/publication.json', 131072)
    const {publication,content} = readPublication(record)
    const {center,artwork,registryV2} = publication
    const document = await get(registry, 5 * MiB)
    const signed = signedCatalog(document, registryV2)
    writeFileSync(catalog, document, {flag:'wx'})
    history(parse(await save('/publication-content.json', 16 * MiB, content)), signed)

    const jobs = new Map()
    function add(path, ref) {
      if (jobs.has(path)) assert.equal(jobs.get(path).bytes, ref.bytes)
      jobs.set(path, ref)
    }
    for (const dir of ['assets','details','en','zh']) mkdirSync(join(folder, centerRoot, dir), {recursive:true})
    const indexes = {}
    for (const locale of ['en','zh']) {
      const raw = parse(await save(centerRoot + '/' + locale + '/index.json', 2 * MiB, center[locale]), undefined, 10)
      indexes[locale] = slim(raw, locale, signed)
      for (const row of raw.entries) {
        const ref = detailReference(row)
        add(centerRoot + '/details/' + ref.sha256 + '.json', ref)
      }
    }
    let manifest = {schemaVersion:1, center, entries:[]}
    if (artwork) {
      mkdirSync(join(folder, artRoot, 'assets'), {recursive:true})
      manifest = parse(await save(artRoot + '/index.json', MiB, artwork), undefined, 4)
      assert(manifest.entries.length > 0, 'Unexpected empty artwork manifest')
    }
    const {originals,selected} = selection(indexes.en, indexes.zh, manifest, center)
    for (const [name,ref] of originals) add(centerRoot + '/assets/' + name, ref)
    for (const [name,ref] of selected) if (name.endsWith('.webp')) add(artRoot + '/assets/' + name, ref)
    const bytes = [...jobs.values()].reduce((total, ref) => total + ref.bytes, 0)
    assert(jobs.size <= 4096 && bytes <= 256 * MiB, 'Candidate exceeds audit budget')
    const queue = jobs.entries()
    async function worker() {
      try {
        for (const [path,ref] of queue) {
          stop.signal.throwIfAborted()
          assert.equal((await save(path, ref.bytes, ref.sha256)).length, ref.bytes)
        }
      } catch (error) {
        stop.abort(error)
        throw error
      }
    }
    // Drain workers before deleting the private staging directory on failure.
    await Promise.allSettled(Array.from({length:6}, worker))
    stop.signal.throwIfAborted()
    await get(registry, 5 * MiB, sha(document))
    await get(site + '/publication.json', 131072, publication.sha256)
    const result = compareCandidate(folder, catalog, publication.sha256, stage, seed, lock)
    return {objects:jobs.size, bytes, ...result}
  } finally {
    stop.abort()
    rmSync(stage, {recursive:true, force:true})
  }
}

if (isMain(import.meta)) {
  try {
    assert.equal(process.argv.length, 2)
    const result = await audit()
    console.log(JSON.stringify(result))
    if (!result.sameIndexes) {
      console.log('::warning::Component artwork has changed. Review the diff before refreshing the pinned seed.')
    }
  } catch (error) {
    // No remote values as Actions commands or multiline annotations.
    const reason = String(error.message).slice(0, 300).replace(/[\r\n#%]/g, ' ')
    console.error('::warning::Artwork audit failed. The approved seed is unchanged.')
    console.error('Audit error', JSON.stringify(reason))
    process.exitCode = 1
  }
}
