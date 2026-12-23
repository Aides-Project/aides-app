import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'
import { test } from 'node:test'

// Exercise the packaged shell script without registering a job on the test Mac.
const macTest = process.platform === 'darwin' ? test : test.skip

function fixture(t) {
  const root = mkdtempSync('/private/tmp/aides-service-')
  t.after(() => rmSync(root, { recursive:true, force:true }))
  for (const dir of ['bin','Resources','Helpers']) mkdirSync(join(root,dir))
  const service = join(root,'Resources/aides-service')
  copyFileSync(join(import.meta.dirname,'../aides-service'),service)
  const write = (file,data='') => writeFileSync(join(root,file),data,{mode:0o700})
  write('loaded')
  write('events')
  write('bin/sleep','#!/bin/bash\nexit 0\n')
  write('Helpers/AidesServer',`#!/bin/bash
set -eu
cd "$AIDES_SERVICE_TEST_ROOT"
echo "$1" >>events
[[ "$1" == workspace-stopped && ! -f loaded ]]
`)
  write('bin/launchctl',`#!/bin/bash
set -eu
cd "$AIDES_SERVICE_TEST_ROOT"
case "$1" in
  disable) touch disabled ;;
  print-disabled)
    if [[ -f disabled ]]; then echo "\\"$AIDES_SERVICE_LABEL\\" => disabled"; fi ;;
  print)
    [[ ! -f inaccessible ]] || exit 5
    if [[ -f removing ]]; then
      remaining=$(<removing)
      if (( remaining > 0 )); then
        echo "$((remaining-1))" >removing
      else
        rm loaded removing
        echo unloaded >>events
      fi
    fi
    [[ -f loaded ]] || exit 113
    if [[ -f reason ]]; then cat reason; fi ;;
  bootout)
    echo bootout >>events
    if [[ ! -f stuck ]]; then echo 3 >removing; fi ;;
  enable) echo enable >>events; rm -f disabled ;;
  bootstrap) [[ ! -f loaded ]] || exit 1; echo bootstrap >>events; touch loaded ;;
  *) echo "unexpected launchctl $1" >&2; exit 2 ;;
esac
`)
  function run(command,expected=0) {
    const result = spawnSync('/bin/bash',[service,command],{
      encoding:'utf8', timeout:10000,
      env:{HOME:root,PATH:join(root,'bin')+':/usr/bin:/bin:/usr/sbin:/sbin',
        AIDES_SERVICE_TEST_ROOT:root, AIDES_SERVICE_LABEL:'org.typogalaxy.aides.server.tests.abcdef'}
    })
    assert.equal(result.status,expected,result.stderr || result.error?.message)
    if (expected === 0) assert.equal(result.stderr,'')
    return result.stdout.trim()
  }
  const events = () => readFileSync(join(root,'events'),'utf8').trim().split('\n').filter(Boolean)
  return {write,run,events}
}

macTest('stop waits for asynchronous bootout before checking the workspace lock',t=>{
  const {run,events} = fixture(t)
  run('stop')
  run('start')
  assert.deepEqual(events(),['bootout','unloaded','workspace-stopped','enable','bootstrap'])
})

macTest('rollback waits for an interrupted stop before enabling the replacement job',t=>{
  const {write,run,events} = fixture(t)
  write('disabled')
  write('removing','3')
  run('start')
  assert.deepEqual(events(),['unloaded','enable','bootstrap'])
})

macTest('a stuck job times out without a workspace check or premature rollback restart',t=>{
  const {write,run,events} = fixture(t)
  write('stuck')
  run('stop',75)
  run('start',75)
  assert.deepEqual(events(),['bootout'])
})

macTest('an inspection error cannot be mistaken for an unloaded job',t=>{
  const {write,run,events} = fixture(t)
  write('inaccessible')
  run('stop',1)
  assert.deepEqual(events(),[])
})

macTest('startup diagnostics distinguish an absent job and an old signing failure on a running job',t=>{
  const {write,run} = fixture(t)
  const reason = 'last exit reason = OS_REASON_CODESIGNING\n'
  write('reason',reason)
  assert.equal(run('startup-failure'),'codesigning')
  write('reason',reason+'pid = 1234\n')
  assert.equal(run('startup-failure'),'')
  run('stop')
  assert.equal(run('startup-failure'),'unloaded')
})
