// Offline local build inputs only. See artwork-seed.md for the provenance and
// review boundary. Neither a cached seed nor a website record grants access.
import assert from 'node:assert/strict'
import { execFileSync } from 'node:child_process'
import {
  lstatSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, renameSync,
  rmSync, writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { dirname, join, resolve, sep } from 'node:path'
import { parseArgs } from 'node:util'
import {
  catalog, detail, fields, hash, history, json, parse, selection, sha, slim, stamp,
} from './artwork-seed-contract.mjs'

const here = import.meta.dirname
const defaultOutput = resolve(here, '../../Sources/AidesDesktop/ComponentArtworkSeed')
const defaultLock = join(here, 'artwork-seed-lock.json')
const keys = {'aides-registry-2026':'kCjR8wjSNyD4E8KI+aypMH0Xlb+mKs235qofB3L7pu0='}
const MiB = 1024 * 1024
const stat = path => lstatSync(path, {throwIfNoEntry:false})
const locales = ['en','zh']

function read(file, limit, digest, bytes) {
  const info = lstatSync(file)
  assert(info.isFile() && info.nlink === 1 && info.size > 0 && info.size <= limit, 'Invalid file or size: ' + file)
  if (bytes !== undefined) assert.equal(info.size, bytes, 'Wrong length: ' + file)
  const data = readFileSync(file)
  assert.equal(data.length, info.size)
  if (digest !== undefined) {
    hash(digest)
    assert.equal(sha(data), digest, 'Wrong digest: ' + file)
  }
  return data
}

function directory(path, expected) {
  assert(lstatSync(path).isDirectory(), 'Expected real directory: ' + path)
  if (expected) assert.deepEqual(readdirSync(path).sort(), [...expected].sort(), 'Unexpected files: ' + path)
}

function decode(files) {
  const temp = mkdtempSync(join(tmpdir(), 'aides-seed-decode-'))
  try {
    const executable = join(temp, 'check')
    execFileSync('/usr/bin/xcrun', ['swiftc','-parse-as-library',
      '-module-cache-path', process.env.SWIFT_MODULECACHE_PATH || join(temp,'modules'),
      resolve(here, '../../Sources/AidesCore/CenterArtwork.swift'),
      join(here, 'check-seed-images.swift'), '-o', executable], {stdio:'inherit'})
    execFileSync(executable, [], {input:json(files), stdio:['pipe','inherit','inherit']})
  } finally {
    rmSync(temp, {recursive:true, force:true})
  }
}

// A fast package/DMG check still validates every digest and header. Preparation
// and sync also decode every referenced file with the shipping ImageIO checks.
function image(path, ref) {
  const data = read(path, 3 * MiB, ref.sha256, ref.bytes)
  if (path.endsWith('.png')) {
    assert.equal(data.subarray(0,8).toString('hex'), '89504e470d0a1a0a')
    assert.equal(data.readUInt32BE(16), ref.width)
    assert.equal(data.readUInt32BE(20), ref.height)
  } else {
    assert.equal(data.subarray(0,4).toString(), 'RIFF')
    assert.equal(data.readUInt32LE(4), data.length - 8)
    assert.equal(data.subarray(8,12).toString(), 'WEBP')
    const tag = data.subarray(12,16).toString()
    if (tag === 'VP8L') {
      const size = data.readUInt32LE(21)
      assert.equal((size & 0x3fff) + 1, ref.width)
      assert.equal(((size >>> 14) & 0x3fff) + 1, ref.height)
    } else {
      assert(tag === 'VP8 ' && ref.width > 256, 'Illustrations must be lossless')
      assert.equal(data.readUInt16LE(26), ref.width)
      assert.equal(data.readUInt16LE(28), ref.height)
    }
  }
  return data
}

function validateSource(source) {
  fields(source, ['sha256','commit','center','artwork','registryV2'])
  hash(source.sha256)
  assert.match(source.commit, /^[0-9a-f]{40}$/)
  fields(source.center, locales)
  for (const locale of locales) hash(source.center[locale])
  if (source.artwork !== null) hash(source.artwork)
  stamp(source.registryV2)
}

function verifySeed(output, lock, full = false) {
  const pin = parse(read(lock, MiB), 2)
  fields(pin, ['schemaVersion','publication','indexes','components'])
  assert.equal(pin.schemaVersion, 1)
  validateSource(pin.publication)
  fields(pin.indexes, [...locales,'artwork'])
  directory(output, ['assets','en.json','zh.json','artwork.json'])
  function index(name, limit) {
    hash(pin.indexes[name])
    return parse(read(join(output, name + '.json'), limit, pin.indexes[name]), undefined,
      name === 'artwork' ? 4 : 10)
  }
  const [en,zh] = locales.map(locale => slim(index(locale, 2 * MiB), locale))
  assert.deepEqual(en.entries.map(row => row.id), pin.components)
  const manifest = index('artwork', MiB)
  if (pin.publication.artwork === null) assert.deepEqual(manifest.entries, [])
  else assert.equal(pin.indexes.artwork, pin.publication.artwork)
  const {selected,byComponent} = selection(en, zh, manifest, pin.publication.center)
  directory(join(output, 'assets'), selected.keys())
  const files = []
  for (const [name, ref] of selected) {
    const path = join(output, 'assets', name)
    image(path, ref)
    files.push({path, ...ref})
  }
  if (full) decode(files)
  const rows = new Map(en.entries.map((row, i) => [
    row.id, sha(json([row, zh.entries[i], byComponent.get(row.id)]))
  ]))
  return {pin, files:selected, rows}
}

export function readPublication(bytes) {
  const record = parse(bytes, 2)
  const {digest:expected,...fields} = record
  assert.equal(expected, sha(JSON.stringify(fields)), 'Invalid publication digest')
  assert(!record.registryExpired)
  if (Object.hasOwn(record, 'artwork')) hash(record.artwork)
  const {commit,center,artwork = null,registryV2} = record
  const publication = {sha256:sha(bytes), commit, center, artwork, registryV2}
  validateSource(publication)
  hash(record.content)
  return {publication, content:record.content}
}

export const signedCatalog = (bytes, stamp) => catalog(bytes, stamp, keys, Date.now())

function generate(folder, registry, digest, output, lock) {
  directory(folder)
  hash(digest)
  const {publication, content} = readPublication(read(join(folder,'publication.json'), 131072, digest))
  const {center, artwork, registryV2} = publication
  const signed = signedCatalog(read(registry, 5 * MiB), registryV2)
  const snapshot = parse(read(join(folder,'publication-content.json'),16 * MiB,content))
  history(snapshot, signed)
  const v1 = join(folder, 'component-center/v1')
  directory(join(folder, 'component-center'))
  directory(v1, [...locales,'assets','details'])
  directory(join(v1, 'details'))
  const indexes = {}, details = new Set()
  const [en, zh] = locales.map(locale => {
    directory(join(v1,locale), ['index.json'])
    const raw = parse(read(join(v1,locale,'index.json'), 2 * MiB, center[locale]), undefined, 10)
    const index = slim(raw, locale, signed)
    for (const row of raw.entries) detail(row, locale, ref => {
      const name = ref.sha256 + '.json'
      details.add(name)
      return read(join(v1,'details',name), 512 * 1024, ref.sha256, ref.bytes)
    })
    const data = json(index)
    indexes[locale] = sha(data)
    writeFileSync(join(output,locale + '.json'), data)
    return index
  })
  directory(join(v1,'details'), details)
  const derived = join(folder, 'component-artwork/v1')
  let manifest = {schemaVersion:1,center,entries:[]}
  if (artwork === null) {
    // The website removes v1 on opt-out, possibly leaving its empty parent.
    const parent = join(folder,'component-artwork')
    if (stat(parent)) directory(parent, [])
  } else {
    directory(join(folder,'component-artwork'))
    directory(derived,['index.json','assets'])
    manifest = parse(read(join(derived,'index.json'), MiB, artwork), undefined, 4)
    assert(manifest.entries.length > 0, 'Unexpected empty published manifest')
  }
  const {originals,selected} = selection(en, zh, manifest, center)
  directory(join(v1,'assets'), originals.keys())
  const webp = [...selected.keys()].filter(name => name.endsWith('.webp'))
  if (artwork) directory(join(derived,'assets'), webp)
  indexes.artwork = sha(json(manifest))
  writeFileSync(join(output,'artwork.json'), json(manifest))
  mkdirSync(join(output,'assets'))
  const files = []
  for (const [name,ref] of new Map([...originals,...selected])) {
    const path = join(name.endsWith('.png') ? v1 : derived, 'assets', name)
    const data = image(path, ref)
    files.push({path, ...ref})
    if (selected.has(name)) writeFileSync(join(output,'assets',name), data)
  }
  decode(files)
  const pin = {schemaVersion:1, publication, indexes, components:signed.map(entry => entry.id)}
  writeFileSync(lock, json(pin,2))
  return verifySeed(output, lock)
}

function diff(previous, candidate) {
  const before = previous?.rows ?? new Map(), after = candidate.rows
  return {
    added:[...after.keys()].filter(id => !before.has(id)),
    removed:[...before.keys()].filter(id => !after.has(id)),
    changed:[...after.keys()].filter(id => before.has(id) && before.get(id) !== after.get(id)),
    addedFiles:[...candidate.files.keys()].filter(file => !previous?.files.has(file)),
    removedFiles:[...(previous?.files.keys() ?? [])].filter(file => !candidate.files.has(file)),
  }
}

// Only compare in the caller's disposable directory. This path has no
// replacement operation and never stages a file in a reviewed checkout.
export function compareCandidate(folder, registry, digest, stage, output = defaultOutput, lock = defaultLock) {
  const previous = verifySeed(output, lock)
  const next = join(stage, 'candidate')
  mkdirSync(next)
  const candidate = generate(folder, registry, digest, next, join(stage, 'candidate.json'))
  checkRevision(previous, candidate)
  return {
    reviewed:previous.pin.publication, observed:candidate.pin.publication,
    sameIndexes:locales.concat('artwork').every(key => previous.pin.indexes[key] === candidate.pin.indexes[key]),
    ...diff(previous, candidate),
  }
}

function checkRevision(previous, candidate) {
  const current = candidate.pin.publication.registryV2, prior = previous.pin.publication.registryV2
  assert(current.revision > prior.revision ||
    (current.revision === prior.revision && current.digest === prior.digest),
    'Catalog rollback or equivocation')
}

function prepare(command, args) {
  const options = Object.fromEntries(['public','registry','publication-sha256','output','lock']
    .map(name => [name, {type:'string'}]))
  const {values,tokens} = parseArgs({args,options,tokens:true})
  assert.equal(tokens.length, Object.keys(values).length, 'Duplicate option')
  assert(values.public && values.registry && values['publication-sha256'],
    'Supply --public DIR --registry FILE --publication-sha256 HEX')
  assert.equal(!!values.output, !!values.lock, 'Pass both --output and --lock for isolated builds')
  const output = resolve(values.output || defaultOutput), lock = resolve(values.lock || defaultLock)
  assert(output !== lock && !lock.startsWith(output + sep))
  const exists = !!stat(output)
  assert.equal(exists, !!stat(lock), 'Restore the previous seed and lock as a pair')
  const previous = exists ? verifySeed(output, lock) : undefined
  const stage = mkdtempSync(join(dirname(output), '.aides-seed-'))
  const next = join(stage, 'seed'), stagedLock = join(stage,'lock.json')
  let backup
  try {
    mkdirSync(next)
    const candidate = generate(resolve(values.public), resolve(values.registry),
      values['publication-sha256'], next, stagedLock)
    if (previous) checkRevision(previous, candidate)
    console.log(JSON.stringify(diff(previous, candidate)))
    if (command === 'check') {
      assert.deepEqual(previous?.pin, candidate.pin, 'Seed differs from the pinned publication')
      return candidate
    }
    if (previous && JSON.stringify(previous.pin) === JSON.stringify(candidate.pin)) return candidate
    // Never merge stale files into a new snapshot. Replace a previously verified
    // tree only, keeping a recoverable copy until the external lock is installed.
    if (exists) {
      renameSync(output, join(stage,'previous'))
      backup = join(stage,'previous')
    }
    try {
      renameSync(next, output)
      renameSync(stagedLock, lock)
    } catch (error) {
      if (!stat(next)) renameSync(output, next)
      if (backup) renameSync(backup, output)
      throw error
    }
    backup = undefined
    return candidate
  } finally {
    if (!backup || !stat(backup)) rmSync(stage, {recursive:true, force:true})
    else console.error('Previous seed preserved at', backup)
  }
}

function run([command,...args]) {
  if (command === 'verify' || command === 'verify-full') {
    assert(args.length <= 2)
    return verifySeed(resolve(args[0] ?? defaultOutput), resolve(args[1] ?? defaultLock), command === 'verify-full')
  }
  assert(command === 'sync' || command === 'check', 'Expected verify, verify-full, sync or check')
  return prepare(command, args)
}

// Node 22 before 22.18 lacks import.meta.main.
export function isMain(meta) {
  return meta.main ?? (process.argv[1] && realpathSync(process.argv[1]) === meta.filename)
}

if (isMain(import.meta)) try {
  assert(Number(process.versions.node.split('.')[0]) >= 22, 'Node.js 22 or later required')
  const {pin,files} = run(process.argv.slice(2))
  console.log('Verified artwork seed', JSON.stringify({
    revision:pin.publication.registryV2.revision, components:pin.components.length,
    files:files.size, bytes:[...files.values()].reduce((sum, ref) => sum + ref.bytes, 0),
    webp:[...files.keys()].filter(file => file.endsWith('.webp')).length,
    publication:pin.publication.sha256,
  }))
} catch (error) {
  console.error('Artwork seed verification failed:', error.message.slice(0, 1000))
  process.exitCode = 1
}
