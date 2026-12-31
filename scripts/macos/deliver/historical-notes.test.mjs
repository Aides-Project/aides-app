import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { releaseBody } from './notes.mjs'
import { test } from 'node:test'

const notes = JSON.parse(readFileSync(new URL('../../../distribution/notes.json', import.meta.url), 'utf8'))

// Public tag targets and Release publication times at the historical backfill.
// Later versions do not require changes to this fixture.
const backfill = [
  ['0.1.0', '2026-12-08T07:09:15Z', 'b77c6d91136237df14d5a7f9a39320330f5b4cd8'],
  ['0.1.1', '2026-12-08T07:54:52Z', '1eecd0a7830c6651dbb87afb97bab6a7330f8dfa'],
  ['0.1.2', '2026-12-08T08:42:03Z', 'def7bebd5b0cc606d22f79c448b5e274737b07ec'],
  ['0.1.3', '2026-12-09T00:13:40Z', 'a27bc4cc266596772bc7f92623eb4023f03c68a8'],
  ['0.2.0', '2026-12-10T03:57:01Z', '78df790c80fbf1fe43e71989882c9d90abb1486d'],
  ['0.2.1', '2026-12-10T09:24:04Z', 'dff47ba4f99cfa41892cdf6a1ad5020a28dabfd5'],
  ['0.2.2', '2026-12-11T11:50:02Z', 'c43747f05dbb96a2bf59627e03e407bd7c304f6f'],
  ['0.2.3', '2026-12-11T23:41:43Z', '1c2a856888e17e93f0b990a8bb588d5bc8dcd9fe'],
  ['0.3.0', '2026-12-13T13:30:01Z', '3c8e28aa6aded4a8d0397611e80871fdaaf3b99f'],
  ['0.4.0', '2026-12-14T06:23:08Z', 'def2c464bb52693287bb6e5160489ca0fbdc7eaa'],
]

test('early releases retain their original tags, times, commits and translated patch notes', () => {
  for (const [tag, publishedAt, commit] of backfill) {
    const matches = notes.filter(row => row.version === tag)
    assert.equal(matches.length, 1, tag)
    const row = matches[0]
    assert.equal(row.tag, tag)
    assert.equal(row.publishedAt, publishedAt, tag)
    assert.equal(row.commit, commit, tag)
    for (const section of ['added', 'improved', 'fixed']) {
      const en = row.en[section]
      const zh = row.zh[section]
      assert.equal(en.length, zh.length, tag + ' ' + section)
      for (const line of en) assert.match(line, /[A-Za-z]/, tag)
      for (const line of zh) assert.match(line, /\p{Script=Han}/u, tag)
    }
    for (const copy of [row.en, row.zh]) {
      assert.ok(copy.added.length || copy.improved.length || copy.fixed.length, tag)
      assert.doesNotMatch(Object.values(copy).flat().join(' '), /https?:\/\/|<!--|aides-bridge/i)
    }
  }
})

test('every release includes all three sections and every English bullet in order', () => {
  for (const row of notes) {
    const body = releaseBody(row.version, 'github')
    assert.deepEqual(body.match(/^### .+$/gm), ['### Added', '### Improved', '### Fixed'])
    assert.doesNotMatch(body, /\p{Script=Han}/u)
    const blocks = body.split('\n### ').slice(1)
    for (const [index, key] of ['added', 'improved', 'fixed'].entries()) {
      assert.ok(row.en[key].length && row.en[key].length === row.zh[key].length)
      const lines = blocks[index].trim().split('\n').slice(2)
      assert.deepEqual(lines.map(line => line.slice(2).replace(/\\(.)/g, '$1')), row.en[key])
    }
  }
})

test('historical changes retain database compatibility and approval facts', () => {
  const database = notes.find(row => row.version === '0.3.0')
  assert.match(database.en.improved.join(' '), /database format is incompatible with earlier versions/)
  assert.match(database.zh.improved.join(' '), /数据库格式与旧版不兼容/)
  const checks = notes.find(row => row.version === '0.4.0')
  assert.match(checks.en.added.join(' '), /check\.sh.*confirm script execution yourself/i)
  assert.match(checks.zh.added.join(' '), /check\.sh.*运行脚本仍需你亲自确认/)
  assert.match(checks.en.improved.join(' '), /bind the script again/)
  assert.match(checks.zh.improved.join(' '), /重新绑定/)
})
