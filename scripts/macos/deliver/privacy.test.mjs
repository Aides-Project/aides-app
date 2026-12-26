import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { resolve } from 'node:path'
import { test } from 'node:test'

const scripts = resolve(import.meta.dirname, '..')

test('0.8.3 cannot reuse the last stable build number', () => {
  const result = spawnSync('bash', [resolve(scripts, 'package.sh'), '0.8.3', '20'], {
    env: { PATH: '/usr/bin:/bin:/usr/sbin:/sbin' }, encoding: 'utf8'
  })
  assert.equal(result.status, 64)
  assert.match(result.stderr, /requires a build newer than 0\.8\.2/)
})

test('macOS desktop privacy resources, entitlements and restricted services', {
  skip: process.platform !== 'darwin'
}, () => {
  const result = spawnSync('python3', ['-I', resolve(scripts, 'test-privacy.py')], { encoding: 'utf8' })
  assert.equal(result.status, 0, result.stderr)
})
