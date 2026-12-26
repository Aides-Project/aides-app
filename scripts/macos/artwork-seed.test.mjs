import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import {
  linkSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, symlinkSync, writeFileSync,
} from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'
import { catalog, history, json, parse, selection, sha, slim } from './artwork-seed-contract.mjs'

const fixture = name => JSON.parse(readFileSync(join(import.meta.dirname, '../../Tests/Fixtures', name)))
const vectors = fixture('ComponentArtwork/vectors.json')
const center = {en:sha(vectors.center.en), zh:sha(vectors.center.zh)}
const en = JSON.parse(vectors.center.en), zh = JSON.parse(vectors.center.zh)
for (const index of [en,zh]) delete index.entries[0].detail
const select = raw => selection(en, zh, parse(Buffer.from(raw), undefined, 4), center)

test('published mappings choose exactly one file per PNG and obey the shared vectors', () => {
  const choice = select(vectors.valid)
  assert.equal(choice.selected.size, 3)
  assert.equal([...choice.selected.keys()].filter(key => key.endsWith('.webp')).length, 2)
  assert.deepEqual(select(vectors.empty).selected, choice.originals)
  for (const {name,json} of [...vectors.invalid,...vectors.mismatch]) {
    assert.throws(() => select(json), name)
  }
  const other = structuredClone(zh)
  other.entries[0].version = '2.0.0'
  assert.throws(() => selection(en, other, JSON.parse(vectors.valid), center))
})

test('registry signature, payload identity and time window are independent requirements', () => {
  const vectors = fixture('Registry/channels.json')
  const {document} = vectors.cases.find(item => item.valid && item.schemaVersion === 2)
  const envelope = JSON.parse(document)
  const payload = Buffer.from(envelope.payload, 'base64')
  const stamp = {schemaVersion:2,revision:JSON.parse(payload).revision,digest:sha(payload)}
  const now = Date.parse(vectors.now)
  assert.equal(catalog(json(envelope), stamp, vectors.keys, now)[0].id, 'writing')
  assert.throws(() => catalog(json(envelope), stamp, {}, now), /Unknown catalog key/)
  assert.throws(() => catalog(json(envelope), {...stamp,revision:2}, vectors.keys, now))
  assert.throws(() => catalog(json(envelope), stamp, vectors.keys, now - 301000))
  assert.throws(() => catalog(json(envelope), stamp, vectors.keys, now + 14 * 86400000))
  envelope.signature = Buffer.alloc(64).toString('base64')
  assert.throws(() => catalog(json(envelope), stamp, vectors.keys, now), /Invalid catalog signature/)
})

test('no silent omissions, stale identities, unreviewed variants or additional display fields', () => {
  const index = structuredClone(en)
  assert.throws(() => slim(index, 'en', [vectors.fact]), /Missing artwork/)
  const previous = index.entries[0]
  for (const [kind, width, height] of [
    ['color',72,72],['mono',24,24],['illustration',128,128],['banner',896,256]
  ]) {
    previous.assets[kind] = [1,2].map(scale => {
      const sha256 = sha(kind + scale)
      return {path:'/component-center/v1/assets/' + sha256 + '.png',
        sha256, bytes:128, width:width * scale, height:height * scale, scale}
    })
  }
  const result = slim(index, 'en', [vectors.fact])
  assert(!('detail' in result.entries[0]) && !('keywords' in result.entries[0]))
  assert.throws(() => slim(index, 'en', [{...vectors.fact, repositoryID:987}]))
  assert.throws(() => slim(index, 'en', [vectors.fact,{id:'missing'}]), /missing/)
  const signed = {...vectors.fact,repository:'Aides-Project/comp-' + vectors.fact.id}
  history({entries:[signed]}, [signed])
  for (const status of ['withdrawn','paused']) {
    assert.throws(() => history({entries:[{...signed,[status]:true}]}, [signed]))
  }
  for (const change of [
    row => row.assets.color[0].path = 'https://example.com/image.png',
    row => row.assets.banner[1].bytes = 3145729,
    row => row.assets.mono[0].scale = 2,
    row => row.summary = '<script></script>',
    row => row.extra = 'unexpected',
  ]) {
    const bad = structuredClone(index)
    change(bad.entries[0])
    assert.throws(() => slim(bad, 'en', [vectors.fact]))
  }
})

test('a fully withdrawn catalog can replace the old seed, but no links or leftovers survive', t => {
  const root = mkdtempSync(join(tmpdir(),'aides-seed-'))
  t.after(() => rmSync(root,{recursive:true,force:true}))
  const parent = join(root,'seed'), assets = join(parent,'assets'), lock = join(root,'lock.json')
  mkdirSync(assets,{recursive:true})
  const indexes = {}
  for (const locale of ['en','zh','artwork']) {
    const data = json(locale === 'artwork' ? {schemaVersion:1,center,entries:[]} :
      {schemaVersion:1,locale,entries:[],daily:[],topics:[],features:[]})
    indexes[locale] = sha(data)
    writeFileSync(join(parent,locale+'.json'),data)
  }
  writeFileSync(lock, json({schemaVersion:1, publication:{
    sha256:sha('fixture'),commit:'a'.repeat(40),center,artwork:null,
    registryV2:{schemaVersion:2,revision:1,digest:sha('v2')},
  }, indexes, components:[]},2))
  function run(status) {
    const result = spawnSync(process.execPath,
      [join(import.meta.dirname,'artwork-seed.mjs'),'verify',parent,lock],{encoding:'utf8'})
    assert.equal(result.status,status,result.stderr)
  }
  run(0)
  writeFileSync(join(assets,'.stale'),'')
  run(1)
  rmSync(join(assets,'.stale'))
  linkSync(join(parent,'en.json'), join(root,'linked'))
  run(1)
  rmSync(join(root,'linked'))
  for (const path of [parent,assets,join(parent,'zh.json'),lock]) {
    renameSync(path,path+'.real')
    symlinkSync(path+'.real',path)
    run(1)
    rmSync(path)
    renameSync(path+'.real',path)
  }
  writeFileSync(join(parent,'en.json'),'{}')
  run(1)
})
