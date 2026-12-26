// Fast source checks for common bypasses. Runtime tests exercise authorization,
// decoding, cancellation and cache behavior. No installation or network needed.
import { readdirSync, readFileSync } from 'node:fs'
import { resolve } from 'node:path'

const required = new Map([
  ['CenterArt.swift', ['references', 'ArtworkView']],
  ['ArtworkView.swift', ['permits', 'peek', 'load']],
  ['CenterMedia.swift', ['invalidate']],
  ['AreaComponentCard.swift', ['InstalledComponentIcon']],
  ['CloudProviderSettings.swift', ['ArtworkView']],
  ...['CenterBrowse', 'CenterRow', 'CenterDetail', 'CenterDetailOverview',
    'ComponentSetup', 'OfficialInstallSheet', 'DesktopUpdateView'].map(name => [name + '.swift', ['CenterArt']])
])

// Existing sensitive surfaces retain their own scoped, nonpublic readers.
const privateReaders = new Set(['WeatherAttribution.swift', 'ComponentPhoto.swift',
  'ComponentContentPreview.swift', 'ComponentFilePreview.swift', 'ComponentRenderer.swift'])

export function inspect(path, swift) {
  // Mask comments and ordinary literals without changing line numbers. Keep
  // the one route literal needed to catch direct component asset requests.
  const code = swift.replace(/"(?:\\.|[^"\\\n])*"|\/\/[^\n]*|\/\*[\s\S]*?\*\//g,
    token => token === '"center"' ? token : token.replace(/[^\n]/g, ' '))
  const errors = []
  function report(pattern, message) {
    for (const hit of code.matchAll(pattern)) {
      const line = code.slice(0, hit.index).split('\n').length
      errors.push(path + ':' + line + ': ' + message)
    }
  }
  for (const method of required.get(path) ?? []) {
    if (!new RegExp('\\b' + method + '\\s*\\(').test(code)) {
      errors.push(path + ': missing ' + method + '() in the shared artwork path')
    }
  }
  report(/\bAsyncImage\b|\bNSImage\s*\(\s*(?:data|contentsOf|contentsOfFile|byReferencing)\s*:/g,
    'use ArtworkView with an authorized ImageSource')
  if (path !== 'CenterRequests.swift') {
    report(/\.request\s*\(\s*"center"/g, 'route center reads through CenterMedia')
  }
  report(/(?:\[[^\]\n:]+:|Dictionary\s*<[^,\n]+,)\s*(?:NSImage|CGImage|Image)\b/g,
    'keep decoded images in ImagePipeline')

  if (privateReaders.has(path)) {
    report(/\.publicCache\b|\bImageStore\b/g, 'keep private and ephemeral content out of the public store')
  }
  const view = /\b(?:View|ViewModifier|ViewBuilder)\b/.test(code)
  const imageCode = /\b(?:CGImage|NSImage|ImageSource|ImageReference|ArtworkView)\b/.test(code) ||
    /(?:Image|Artwork|Thumbnail|Banner|Illustration|Icon|Logo|Cover)/.test(path)
  const storage = path === 'ImageStore.swift' || path === 'ImagePipeline.swift'
  if (view || (imageCode && !storage) || required.has(path)) {
    if (path !== 'WeatherAttribution.swift') {
      report(/\b(?:URLSession|URLSessionConfiguration|URLRequest|URLCache)\b|\.(?:data|bytes|download)\s*\(\s*from\s*:/g,
        'use the authenticated transport behind the source adapter')
    }
    // Existing localization code reads a bundled dictionary in the picker file.
    if (path !== 'DesktopLocalization.swift') {
      report(/\b(?:NS)?Data\s*\(\s*contentsOf(?:File)?\s*:/g, 'delegate image reads to ImageStore')
    }
    // The Markdown parser caches text layout, independent of image loading.
    const cache = path === 'ChatMarkdownView.swift' ? /\bNSCache\b(?!<NSString, Entry>)/g : /\bNSCache\b/g
    report(cache, 'use ImagePipeline for image caching')
    report(/\.cachesDirectory\b|\bImageStore\s*\(/g, 'do not maintain a second disk cache')
  }
  if (required.has(path) && path !== 'ArtworkView.swift') {
    report(/\bImage\s*\(\s*(?:decorative|nsImage|uiImage)\s*:/g, 'draw through ArtworkView')
    report(/\[\s*[^:\]\n]+:\s*Data\b|\.write\s*\(\s*to\s*:/g, 'keep image bytes in ImageStore')
  }
  if (view && !privateReaders.has(path)) {
    report(/\bCGImageSourceCreate\w*\s*\(/g, 'decode off main in ImageSource')
  }
  return errors
}

export function checkDesktop(directory = resolve(import.meta.dirname, '../../Sources/AidesDesktop')) {
  const paths = readdirSync(directory, { recursive: true }).filter(path => path.endsWith('.swift')).sort()
  const errors = paths.flatMap(path => inspect(path, readFileSync(resolve(directory, path), 'utf8')))
  for (const path of required.keys()) {
    if (!paths.includes(path)) errors.push(path + ': missing artwork surface')
  }
  return errors
}

if (import.meta.main) {
  const errors = checkDesktop()
  if (errors.length) {
    console.error(errors.join('\n'))
    process.exitCode = 1
  }
}
