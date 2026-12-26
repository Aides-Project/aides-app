// Node 24+, from this checkout:
// AIDES_COMPONENT_CLI=../components/cli/index.mts node scripts/test-component-archives.mjs dist/*.zip
// Point AIDES_SWIFT_SCRATCH at a dedicated SwiftPM build directory if needed.
// Only the trusted CLI runs here. Packages are parsed and never executed.
import assert from 'node:assert/strict'
import {spawnSync} from 'node:child_process'
import {mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync} from 'node:fs'
import {tmpdir} from 'node:os'
import {dirname, join, resolve} from 'node:path'
import {pathToFileURL} from 'node:url'

const archives = process.argv.slice(2)
assert(archives.length && process.env.AIDES_COMPONENT_CLI, 'Supply AIDES_COMPONENT_CLI and one or more ZIP archives.')
const cli = dirname(resolve(process.env.AIDES_COMPONENT_CLI))
const load = name => import(pathToFileURL(join(cli, 'lib', name + '.mts')))
const {archive, pack, sha256, unzip} = await load('archive')
const {validate} = await load('validator')
const {requirements, checkInstallation, checkServer, manageRequest} = await load('isolated')
const {controlRefs} = await load('controls')

function prepare(root, path, index) {
  const bytes = archive(path)
  const files = unzip(bytes)
  const {manifest, connectors, chatPages} = validate(files)
  const required = requirements(connectors, controlRefs(manifest, files), chatPages)
  const key = index + '-' + manifest.id
  const folder = join(root, key)
  mkdirSync(folder)
  writeFileSync(join(folder, 'package.zip'), bytes)
  let rejected = 0
  function bad(name, zip) {
    assert.throws(() => validate(unzip(zip)), 'CLI accepted ' + name + ' for ' + key)
    writeFileSync(join(folder, 'reject-' + name), zip)
    rejected++
  }
  const corrupt = Buffer.from(bytes)
  corrupt[corrupt.length - 1] ^= 1
  bad('trailer', corrupt)
  const duplicate = files.get('component.json').toString().replace('{', '{"id":"duplicate",')
  bad('duplicate', pack(new Map(files).set('component.json', Buffer.from(duplicate))))
  if (files.has('locales/en.json')) {
    const missing = new Map(files)
    missing.delete('locales/en.json')
    bad('english', pack(missing))
  }
  for (const entry of manifest.connectors ?? []) {
    const body = JSON.parse(files.get(entry.entry))
    const host = body.operations?.find(op => op.execution.adapter === 'host')
    if (!host) continue
    host.execution.version++
    bad('abi', pack(new Map(files).set(entry.entry, Buffer.from(JSON.stringify(body)))))
    break
  }
  return {folder, files, required, manifest, rejected, digest: sha256(bytes)}
}

function compare({folder, files, required, manifest, rejected, digest}) {
  const output = JSON.parse(readFileSync(join(folder, 'projection.json')))
  const {response: {installation, generation}, catalog, legacy, old, definitions, hashes} = output
  assert.equal(output.rejected, rejected)
  assert.equal(catalog.installations.length, 1)
  checkServer(manageRequest('catalog'), required)
  checkInstallation(catalog, required, installation, generation)
  assert.throws(() => checkInstallation(catalog, required, installation, 'stale'))
  assert.throws(() => checkInstallation(catalog, {...required, unknown: 1}, installation, generation))
  const row = catalog.installations[0]
  assert.equal(legacy.installations[0].incompatible, Object.keys(required).length > 0)
  const upgrade = ['apple', 'driveView', 'plotView', 'chatSummary', 'ecosystemServices'].some(k => k in required)
  assert.equal(old.installations[0].incompatible, upgrade)
  const expected = {}
  for (const [name, bytes] of files) {
    if (name.endsWith('.json') && name !== 'component.json') expected[name] = JSON.parse(bytes)
  }
  assert.deepEqual(definitions, expected)
  assert.deepEqual(hashes, Object.fromEntries([...files].map(([k, v]) => [k, sha256(v)])))
  // The catalog projects a runtime subset. Skill defaults may come from front matter.
  for (const key of ['id','name','version','schemaVersion','minAidesVersion','description','icon','configuration']) {
    assert.deepEqual(row.manifest[key], manifest[key])
  }
  let operations = 0
  for (const kind of ['connectors', 'skills', 'views', 'widgets']) {
    const entries = manifest[kind] ?? []
    const actual = row.manifest[kind] ?? []
    assert.equal(actual.length, entries.length)
    for (const [i, entry] of entries.entries()) {
      for (const [key, value] of Object.entries(entry)) {
        if (key !== 'icon') assert.deepEqual(actual[i][key], value)
      }
      if (kind === 'connectors') {
        const body = expected[entry.entry]
        assert.deepEqual(row.connectors[entry.id].operations, body.operations)
        operations += body.operations?.length ?? 0
      }
    }
  }
  console.log(JSON.stringify({id: manifest.id, version: manifest.version, digest, required,
    files: files.size, definitions: Object.keys(definitions).length, operations, rejected, upgrade}))
}

const root = mkdtempSync(join(tmpdir(), 'aides-archive-parity-'))
try {
  const cases = archives.map((path, index) => prepare(root, path, index))
  const args = ['test', '--build-system', 'native', '--no-parallel', '--jobs', process.env.JOBS ?? '2',
    '--filter', 'ComponentArchiveParityTests']
  if (process.env.AIDES_SWIFT_SCRATCH) args.push('--scratch-path', process.env.AIDES_SWIFT_SCRATCH)
  const run = spawnSync('swift', args, {stdio: ['ignore', 2, 2], env: {...process.env, AIDES_ARCHIVE_PARITY: root}})
  if (run.error) throw run.error
  assert.equal(run.status, 0, 'Swift archive parity tests failed')
  for (const sample of cases) {
    try { compare(sample) }
    catch (error) {
      console.error('Projection mismatch:', sample.manifest.id, sample.manifest.version)
      throw error
    }
  }
} finally {
  rmSync(root, {recursive: true, force: true})
}
