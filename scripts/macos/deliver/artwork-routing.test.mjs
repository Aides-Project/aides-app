import assert from 'node:assert/strict'
import { test } from 'node:test'
import { checkDesktop, inspect } from '../check-artwork-routing.mjs'

test('desktop artwork uses the shared path', () => {
  assert.deepEqual(checkDesktop(), [])
})

test('new views report network and cache bypasses at their source lines', () => {
  const hits = inspect('Gallery/Cover.swift', [
    'struct Cover: View {',
    '  var body: some View { SwiftUI.AsyncImage(url: url) }',
    '  let cache = NSCache<NSString, NSData>()',
    '  static var images = [String: CGImage]()',
    '  let session = URLSession.shared',
    '  let bytes = try Data(',
    '    contentsOf: url)',
    '  let icon = NSImage(contentsOf: url)',
    '  let directory = URL.cachesDirectory',
    '  let reply = await client.request("center", payload)',
    '}'
  ].join('\n'))
  assert.deepEqual(hits.map(hit => hit.split(': ').shift()).sort(),
    [2, 3, 4, 5, 6, 8, 9, 10].map(line => 'Gallery/Cover.swift:' + line).sort())
})

test('an adapter cannot host its own cache and private readers cannot opt into public persistence', () => {
  assert.match(inspect('Covers.swift', 'final class Covers: ImageSource { let bytes = NSCache<NSString, NSData>() }')[0],
    /ImagePipeline/)
  assert.match(inspect('Cache.swift', 'let images = NSCache<NSString, CGImage>()')[0], /ImagePipeline/)
  for (const path of ['ComponentPhoto.swift', 'WeatherAttribution.swift', 'ComponentFilePreview.swift']) {
    assert.match(inspect(path, 'let policy: ImagePolicy = .publicCache')[0], /private/)
  }
})

test('comments and labels cannot satisfy or trigger the guard', () => {
  assert.deepEqual(inspect('CenterRow.swift', '/* CenterArt() */ Text("CenterArt()")'),
    ['CenterRow.swift: missing CenterArt() in the shared artwork path'])
  assert.deepEqual(inspect('CenterRow.swift', [
    '// AsyncImage(url: url)',
    '/* NSCache */ CenterArt(entry: entry, kind: "mono", size: 20)',
    'Image(systemName: "shippingbox")',
    'Text("https://example.invalid/URLSession")'
  ].join('\n')), [])
  const errors = inspect('CenterRow.swift', 'CenterArt()\nImage(decorative: image, scale: 1)\nlet raw = [String: Data]()')
  assert.equal(errors.length, 2)
})
