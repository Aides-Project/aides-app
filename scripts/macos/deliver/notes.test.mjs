import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { catalog, releaseBody } from './notes.mjs'

const draft={
  version:'2.0.1',
  en:{added:['Pin a widget.'],improved:[],fixed:['Keep [links](test) as text.'],upgrade:['Back up first.']},
  zh:{added:['固定小组件。'],improved:[],fixed:['将链接保留为文本。'],upgrade:['请先备份。']}
}
const archived={...draft,version:'2.0.0',tag:'v2.0.0',commit:'a'.repeat(40),publishedAt:'2024-06-01T10:11:12Z'}

function fixture(t) {
  const root=mkdtempSync(join(tmpdir(),'aides-notes-'))
  t.after(()=>rmSync(root,{recursive:true,force:true}))
  mkdirSync(join(root,'upcoming'))
  const history=(...rows)=>writeFileSync(join(root,'notes.json'),JSON.stringify([archived,...rows]))
  history()
  return {root,history,preview:row=>writeFileSync(join(root,'upcoming','2.0.1.json'),JSON.stringify(row))}
}

test('legacy history and a tag-only release render one bilingual body from the reviewed copy',t=>{
  const {root,history}=fixture(t)
  history(draft)
  const body=releaseBody('v2.0.1','github',root)
  assert.equal(body,releaseBody('2.0.1','github',root))
  assert.match(body,/### Added\n\n- Pin a widget\./)
  assert.match(body,/### 修复\n\n- 将链接保留为文本。/)
  assert.ok(body.includes('\\[links\\](test)'))
  assert.doesNotMatch(body,/Improved|改进|2024-|https:|2\.0\.0/)
  assert.match(releaseBody('2.0.0','github',root),/Aides 2\.0\.0/)
  assert.throws(()=>releaseBody('2.0.1','production',root),/Missing approved/)
  assert.throws(()=>releaseBody('v2.0.2','github',root),/Missing approved/)
  assert.throws(()=>releaseBody('v2.0.1-rc.1','github',root),/Invalid stable/)
})

test('production requires the matching bilingual preview with upgrade instructions',t=>{
  const {root,history,preview}=fixture(t)
  preview(draft)
  const body=releaseBody('v2.0.1','production',root)
  assert.match(body,/https:\/\/aides.dev\/changelog\/2.0.1/)
  assert.match(body,/https:\/\/aides.dev\/zh\/changelog\/2.0.1/)
  assert.throws(()=>releaseBody('2.0.1','github',root),/Missing approved/)
  preview({...draft,version:'2.0.2'})
  assert.throws(()=>catalog(root),/filename/)
  preview(archived)
  assert.throws(()=>catalog(root),/publication facts/)
  preview({...draft,en:{...draft.en,upgrade:[]},zh:{...draft.zh,upgrade:[]}})
  assert.throws(()=>catalog(root),/upgrade/)
  preview(draft)
  history(draft)
  assert.throws(()=>catalog(root),/Duplicate/)
})

test('duplicate and incomplete facts, unsafe text, untranslated rows and ambiguous JSON fail closed',t=>{
  const {root,history}=fixture(t)
  for (const patch of [
    {version:'2.0.0'},{tag:'2.0.1'},{...archived,version:'2.0.1'},
    {...archived,version:'2.0.1',tag:'2.0.1',publishedAt:'2024-02-30T12:00:00Z'},
    {zh:null},{zh:{...draft.zh,added:[]}},{en:{...draft.en,other:[]}},
    ...['  ','<!-- hidden -->','text\n### Title','a'.repeat(2000)].map(line=>({en:{...draft.en,added:[line]}}))
  ]) {
    history({...draft,...patch})
    assert.throws(()=>catalog(root))
  }
  writeFileSync(join(root,'notes.json'),'[{"version":"2.0.0",'+JSON.stringify(archived).slice(1)+']')
  assert.throws(()=>catalog(root),/Duplicate key/)
  history()
  symlinkSync('../notes.json',join(root,'upcoming','2.0.1.json'))
  assert.throws(()=>catalog(root),/bounded/)
})
