import { test } from 'node:test'
import assert from 'node:assert/strict'
import { mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { catalog, releaseBody } from './notes.mjs'

const draft={
  version:'2.0.1',
  en:{added:['Pin a widget.'],improved:['Resize widgets.'],fixed:['Keep [links](test) as text.']},
  zh:{added:['固定小组件。'],improved:['调整小组件尺寸。'],fixed:['将链接保留为文本。']}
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

test('legacy history and a tag-only release render an English GitHub body from the reviewed copy',t=>{
  const {root,history}=fixture(t)
  history(draft)
  const body=releaseBody('v2.0.1','github',{root})
  assert.equal(body,releaseBody('2.0.1','github',{root}))
  assert.deepEqual(body.match(/^### .+$/gm),['### Added','### Improved','### Fixed'])
  assert.match(body,/### Added\n\n- Pin a widget\./)
  assert.doesNotMatch(body,/\p{Script=Han}/u)
  assert.ok(body.includes('\\[links\\](test)'))
  assert.doesNotMatch(body,/Upgrade|改进|2024-|https:|2\.0\.0/)
  assert.match(releaseBody('2.0.0','github',{root}),/Aides 2\.0\.0/)
  assert.match(releaseBody('v2.0.0','github',{root,commit:archived.commit}),/Aides 2\.0\.0/)
  assert.throws(()=>releaseBody('v2.0.0','github',{root,commit:'b'.repeat(40)}),/archived facts/)
  assert.throws(()=>releaseBody('2.0.0','github',{root,commit:archived.commit}),/archived facts/)
  assert.throws(()=>releaseBody('2.0.1','production',{root}),/Missing approved/)
  assert.throws(()=>releaseBody('v2.0.2','github',{root}),/Missing approved/)
  assert.throws(()=>releaseBody('v2.0.1-rc.1','github',{root}),/Invalid stable/)
})

test('production requires the matching bilingual preview with three sections',t=>{
  const {root,history,preview}=fixture(t)
  preview(draft)
  const body=releaseBody('v2.0.1','production',{root})
  assert.doesNotMatch(body,/\p{Script=Han}|### Upgrade/u)
  assert.match(body,/https:\/\/aides.dev\/changelog\/2.0.1/)
  assert.match(body,/https:\/\/aides.dev\/zh\/changelog\/2.0.1/)
  assert.throws(()=>releaseBody('2.0.1','github',{root}),/Missing approved/)
  preview({...draft,version:'2.0.2'})
  assert.throws(()=>catalog(root),/filename/)
  preview(archived)
  assert.throws(()=>catalog(root),/publication facts/)
  preview({...draft,en:{...draft.en,upgrade:[]},zh:{...draft.zh,upgrade:[]}})
  assert.throws(()=>catalog(root),/unknown section/)
  preview(draft)
  history(draft)
  assert.throws(()=>catalog(root),/Duplicate/)
})

test('duplicate and incomplete facts, unsafe text, untranslated rows and ambiguous JSON fail closed',t=>{
  const {root,history}=fixture(t)
  for (const patch of [
    {version:'2.0.0'},{tag:'2.0.1'},{...archived,version:'2.0.1'},
    {...archived,version:'2.0.1',tag:'2.0.1',publishedAt:'2024-02-30T12:00:00Z'},
    {en:{...draft.en,fixed:[]},zh:{...draft.zh,fixed:[]}},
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

test('the independent notification only wakes the website after delivery and tolerates a missing or failed dispatch',async()=>{
  const {readFileSync}=await import('node:fs')
  const {spawnSync}=await import('node:child_process')
  const workflow=readFileSync(new URL('../../../.github/workflows/release.yml',import.meta.url),'utf8')
  const job=workflow.split('\n  notify-website:\n')[1].split(/\n  \S/)[0]
  assert.match(job,/needs: deliver\n    if: needs\.deliver\.result == 'success' && github\.repository_id == '1467282281'/)
  assert.match(job,/permissions: \{\}/)
  assert.match(job,/continue-on-error: true/)
  assert.deepEqual(job.match(/secrets\.\w+/g),['secrets.WEBSITE_DISPATCH_TOKEN'])
  assert.doesNotMatch(job,/uses:|AIDES_RELEASE_CHANNEL|client_payload/)
  const script=job.split('        run: |\n')[1]
  for (const [token,status] of [['',0],['fixture',0],['fixture',1]]) {
    const result=spawnSync('/bin/bash',['-e','-c',
      'gh() { echo "called $*"; return "$STUB_STATUS"; }\n'+script],{
      env:{PATH:'/nonexistent',GH_TOKEN:token,STUB_STATUS:String(status)},encoding:'utf8'
    })
    assert.equal(result.status,0,result.stderr)
    const output=result.stdout.trim().split('\n')
    if (token) {
      assert.equal(output[0],'called api repos/Aides-Project/website/dispatches -X POST -f event_type=macos-published')
      assert.equal(output.length,status ? 2 : 1)
      if (status) assert.match(output[1],/::warning::/)
    } else assert.match(result.stdout,/^::notice::[^\n]+\n$/)
    assert.doesNotMatch(result.stdout,/fixture/)
  }
})
