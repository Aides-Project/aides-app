// Restricted, reproducible subset of the published Component Center documents.
// Display data never grants catalog eligibility. Keep aligned with CenterDocuments.
import assert from 'node:assert/strict'
import { createHash, createPublicKey, verify } from 'node:crypto'

export const sha = bytes => createHash('sha256').update(bytes).digest('hex')
export const json = (value, indent) => Buffer.from(JSON.stringify(value, null, indent) + '\n')
export const hash = value => assert.match(value, /^[a-f0-9]{64}$/)
const id = value => assert.match(value, /^[a-z][a-z0-9_-]{0,63}$/)
const natural = value => assert(Number.isSafeInteger(value) && value > 0)
const identity = ['id','repositoryID','ownerID','version','commit','digest','minAidesVersion']
const specs = {color:[72,72,128],mono:[24,24,128],illustration:[128,128,384],banner:[896,256,3072]}
const same = (entry, fact) => identity.every(key => entry[key] === fact?.[key])

export function fields(object, keys) {
  assert.deepEqual(Object.keys(object).sort(), [...keys].sort())
}

// The publisher emits compact JSON + LF or a two-space publication record.
// Round-trip before trusting numbers, duplicate keys, UTF-8 or nesting.
export function parse(bytes, indent, maxDepth = 16) {
  let depth = 0, quoted = false
  for (let i = 0; i < bytes.length; i++) {
    const c = bytes[i]
    if (quoted && c === 92) i++
    else if (c === 34) quoted = !quoted
    else if (!quoted && (c === 123 || c === 91)) assert(++depth <= maxDepth, 'Excessive depth')
    else if (!quoted && (c === 125 || c === 93)) depth--
  }
  const object = JSON.parse(bytes)
  assert(bytes.equals(json(object, indent)), 'Noncanonical JSON')
  return object
}

function plain(value, limit = 512) {
  assert(typeof value === 'string' && Buffer.byteLength(value) <= limit)
  assert.doesNotMatch(value, /[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f\p{Bidi_Control}]|<\/?[a-zA-Z][^>]*>|\]\s*\(/u)
}

export function stamp(value) {
  fields(value, ['revision','digest','schemaVersion'])
  assert.equal(value.schemaVersion, 2)
  natural(value.revision)
  hash(value.digest)
}

function base64(value) {
  const bytes = Buffer.from(value, 'base64')
  assert.equal(bytes.toString('base64'), value)
  return bytes
}

// Only the CLI's compiled-in keyring is used for synchronization. The existing
// cross-project channel vectors exercise this function with their own keyring.
export function catalog(document, expected, keys, now) {
  stamp(expected)
  const envelope = parse(document)
  fields(envelope, ['keyId','payload','signature'])
  assert(Object.hasOwn(keys, envelope.keyId), 'Unknown catalog key')
  const key = createPublicKey({format:'jwk', key:{
    kty:'OKP', crv:'Ed25519', x:base64(keys[envelope.keyId]).toString('base64url')
  }})
  const payload = base64(envelope.payload)
  assert(verify(null, payload, key, base64(envelope.signature)), 'Invalid catalog signature')
  assert.equal(sha(payload), expected.digest, 'Catalog digest differs')
  const value = parse(Buffer.concat([payload, Buffer.from('\n')]))
  fields(value, ['schemaVersion','revision','issuedAt','expiresAt','entries'])
  assert.equal(value.schemaVersion, 2)
  assert.equal(value.revision, expected.revision)
  const issued = Date.parse(value.issuedAt), expires = Date.parse(value.expiresAt)
  for (const field of ['issuedAt','expiresAt']) {
    assert.equal(new Date(value[field]).toISOString().replace('.000Z','Z'), value[field])
  }
  assert(issued < expires && expires - issued <= 14 * 86400000 &&
    issued <= now + 300000 && now < expires, 'Catalog outside validity window')
  identities(value.entries)
  for (const entry of value.entries) assert.equal(entry.repository, 'Aides-Project/comp-' + entry.id)
  return value.entries
}

function identities(entries) {
  assert(Array.isArray(entries) && entries.length <= 1024)
  const repos = new Set()
  let previous = ''
  for (const entry of entries) {
    id(entry.id)
    natural(entry.repositoryID)
    assert.equal(entry.ownerID, 368857922)
    assert(previous < entry.id && !repos.has(entry.repositoryID), 'Conflicting catalog identity')
    previous = entry.id
    repos.add(entry.repositoryID)
    assert.match(entry.commit, /^[a-f0-9]{40}([a-f0-9]{24})?$/)
    hash(entry.digest)
    for (const version of [entry.version, entry.minAidesVersion]) {
      assert.match(version, /^\d+\.\d+\.\d+$/)
      assert(version.split('.').every(part => Number.isSafeInteger(+part) && String(+part) === part))
    }
  }
}

export function history(snapshot, entries) {
  assert(Array.isArray(snapshot.entries))
  for (const entry of entries) {
    const rows = snapshot.entries.filter(item => item.id === entry.id && item.version === entry.version)
    assert(rows.length === 1 && same(rows[0], entry) && entry.repository === rows[0].repository &&
      !rows[0].withdrawn && !rows[0].paused, 'Ineligible publication entry: ' + entry.id)
  }
}

function layout(index, ids) {
  function members(values, allowed = ids) {
    assert(Array.isArray(values) && values.length === new Set(values).size)
    assert(values.every(value => allowed.has(value)), 'Unknown layout reference')
  }
  members(index.daily)
  members(index.features.map(row => row.id))
  for (const row of index.features) {
    fields(row, ['id','title','subtitle'])
    plain(row.title)
    plain(row.subtitle, 2048)
  }
  const topics = new Set()
  for (const topic of index.topics) {
    fields(topic, ['id','title','tint','imageID','members'])
    id(topic.id)
    assert(!topics.has(topic.id) && ['blue','purple','sand'].includes(topic.tint))
    topics.add(topic.id)
    plain(topic.title)
    members(topic.members)
    assert(topic.members.includes(topic.imageID))
  }
}

function image(ref, kind, scale) {
  hash(ref.sha256)
  const [width,height,kb] = specs[kind]
  assert.equal(ref.scale, scale)
  assert.equal(ref.width, width * scale)
  assert.equal(ref.height, height * scale)
  natural(ref.bytes)
  assert(ref.bytes <= kb * 1024)
}

export function slim(index, locale, signed) {
  fields(index, ['schemaVersion','locale','entries','features','daily','topics'])
  assert(index.schemaVersion === 1 && index.locale === locale)
  identities(index.entries)
  if (signed) {
    const found = new Set(index.entries.map(item => item.id))
    const missing = signed.filter(entry => !found.has(entry.id)).map(entry => entry.id)
    assert(!missing.length, 'Missing recommendations: ' + missing.join(', '))
    assert.equal(signed.length, index.entries.length)
  }
  const entries = index.entries.map((row, i) => {
    const {keywords, detail, ...entry} = row
    if (signed) {
      assert(same(entry, signed[i]), 'Catalog identity mismatch: ' + entry.id)
      assert(Array.isArray(keywords) && keywords.length <= 16)
      for (const keyword of keywords) plain(keyword)
    } else assert(!Object.hasOwn(row, 'keywords') && !Object.hasOwn(row, 'detail'))
    fields(entry, [...identity,'name','englishName','summary','assets'])
    plain(entry.name)
    plain(entry.englishName)
    plain(entry.summary, 2048)
    fields(entry.assets, Object.keys(specs))
    for (const [kind, refs] of Object.entries(entry.assets)) {
      assert(Array.isArray(refs) && refs.length === 2, 'Missing artwork for ' + entry.id + '/' + kind)
      for (const [index, ref] of refs.entries()) {
        fields(ref, ['path','sha256','bytes','width','height','scale'])
        image(ref, kind, index + 1)
        assert.equal(ref.path, '/component-center/v1/assets/' + ref.sha256 + '.png')
      }
    }
    return entry
  })
  layout(index, new Set(entries.map(entry => entry.id)))
  return {...index, entries}
}

export function detailReference(row) {
  const ref = row.detail
  fields(ref, ['path','sha256','bytes'])
  hash(ref.sha256)
  assert.equal(ref.path, '/component-center/v1/details/' + ref.sha256 + '.json')
  natural(ref.bytes)
  assert(ref.bytes <= 512 * 1024)
  return ref
}

export function detail(row, locale, read) {
  const content = parse(read(detailReference(row)))
  assert(content.schemaVersion === 1 && content.locale === locale && same(content, row), 'Detail mismatch')
}

const key = (png, kind, scale) => [png,kind,scale,'final'].join(':')

export function selection(en, zh, manifest, center) {
  const common = index => index.entries.map(({name,summary,...row}) => row)
  assert.deepEqual(common(en), common(zh), 'Center locales disagree')
  fields(manifest, ['schemaVersion','center','entries'])
  assert.equal(manifest.schemaVersion, 1)
  assert.deepEqual(manifest.center, center)
  assert(Array.isArray(manifest.entries) && manifest.entries.length <= 4096)
  const variants = new Map()
  let previous = ''
  for (const ref of manifest.entries) {
    fields(ref, ['png','kind','scale','role','format','sha256','bytes','width','height'])
    hash(ref.png)
    assert(['illustration','banner'].includes(ref.kind) && [1,2].includes(ref.scale))
    assert(ref.role === 'final' && ref.format === 'webp')
    image(ref, ref.kind, ref.scale)
    const k = key(ref.png, ref.kind, ref.scale)
    assert(previous < k, 'Duplicate or unsorted artwork')
    previous = k
    variants.set(k, ref)
  }
  const selected = new Map(), originals = new Map(), used = new Set(), byComponent = new Map()
  function add(map, ref, format) {
    const {sha256,bytes,width,height} = ref
    const file = sha256 + '.' + format, descriptor = {sha256,bytes,width,height}
    if (map.has(file)) assert.deepEqual(map.get(file), descriptor, 'Conflicting asset')
    map.set(file, descriptor)
  }
  for (const {id,assets} of en.entries) {
    const files = []
    byComponent.set(id, files)
    for (const [kind, refs] of Object.entries(assets)) for (const ref of refs) {
      add(originals, ref, 'png')
      const k = key(ref.sha256, kind, ref.scale)
      files.push(variants.get(k)?.sha256 ?? ref.sha256)
      if (variants.has(k)) {
        used.add(k)
        add(selected, variants.get(k), 'webp')
      } else add(selected, ref, 'png')
    }
  }
  assert.equal(used.size, variants.size, 'Unreferenced WebP mapping')
  return {selected, originals, byComponent}
}
