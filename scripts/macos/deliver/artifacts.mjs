import { createHash, createPublicKey, verify } from 'node:crypto'
import { lstatSync, readFileSync, readdirSync } from 'node:fs'
import { join } from 'node:path'

export const publicKey = createPublicKey({
  format: 'jwk', key: {kty:'OKP',crv:'Ed25519',x:Buffer.from('coNeb5xea8czBpJQH8QKpH24RrR60wJlcLfPEjySKss=','base64').toString('base64url')}
})
export const repository = 'Aides-Project/aides-app'
export const base = 'https://download.aides.dev/macos/'
export const oldBase = 'https://github.com/' + repository + '/releases/'
export const maxDMG = 1024 * 1024 * 1024
export const sha = bytes => createHash('sha256').update(bytes).digest('hex')
export function requireValid(condition, message) {
  if (!condition) throw new Error(message)
}
export function version(tag) {
  requireValid(typeof tag === 'string' && /^v?(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$/.test(tag),'Invalid stable release tag')
  const clean = tag.replace(/^v/,'')
  requireValid(clean.split('.').every(n=>Number(n)<=4294967295),'Invalid version component')
  return clean
}
export function compare(a,b) {
  const x=version(a).split('.').map(Number),y=version(b).split('.').map(Number)
  return x[0]-y[0] || x[1]-y[1] || x[2]-y[2]
}
const decode = bytes => new TextDecoder('utf-8',{fatal:true,ignoreBOM:true}).decode(bytes)
const positive = n => Number.isSafeInteger(n) && n > 0
const fields = 'schemaVersion version build publishedAt minimumSystemVersion architecture filename sizeBytes sha256 downloadURL checksumsURL releaseNotesURL'.split(' ')
export function destinations(v,tag,channel) {
  requireValid(version(tag)===v && ['production','github'].includes(channel),'Invalid channel or tag')
  const github=channel==='github'
  const root=github ? oldBase+'download/'+tag+'/' : base+v+'/'
  return {downloadURL:root+'Aides-'+v+'-arm64.dmg',checksumsURL:root+'SHA256SUMS.txt',
    releaseNotesURL:github ? oldBase+'tag/'+tag : 'https://aides.dev/changelog/'+v}
}
export function metadata(bytes,channel='production',tag) {
  requireValid(bytes.length <= 16384,'Oversized release metadata')
  const text = decode(bytes), m = JSON.parse(text)
  requireValid(m && !text.includes("\\") && Object.keys(m).length===fields.length && fields.every(k=>Object.hasOwn(m,k))
    && [...text.matchAll(/"(?:[^"\\]|\\.)*"\s*:/g)].length===fields.length,'Unexpected or duplicate release field')
  const v = version(m.version)
  requireValid(m.version===v && m.schemaVersion===1 && positive(m.build) && m.architecture==='arm64'
    && typeof m.publishedAt==='string' && /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/.test(m.publishedAt)
    && Number.isFinite(Date.parse(m.publishedAt))
    && new Date(m.publishedAt).toISOString().replace('.000Z','Z')===m.publishedAt && typeof m.minimumSystemVersion==='string'
    && /^\d+\.\d+(?:\.\d+)?$/.test(m.minimumSystemVersion) && +m.minimumSystemVersion.split('.')[0]>=15
    && m.minimumSystemVersion.split('.').every(n=>String(+n)===n && +n<=4294967295),
    'Invalid release record')
  const urls=destinations(v,tag??v,channel)
  requireValid(m.filename==='Aides-'+v+'-arm64.dmg' && positive(m.sizeBytes)
    && typeof m.sha256==='string' && /^[a-f0-9]{64}$/.test(m.sha256)
    && Object.entries(urls).every(([name,url])=>m[name]===url),'Unexpected release assets or destination')
  return m
}

function signature(value) {
  const bytes = Buffer.from(value,'base64')
  requireValid(bytes.length===64 && bytes.toString('base64')===value,'Invalid Ed25519 signature')
  return bytes
}

// Verify raw Sparkle bytes including the original signed XML warning. Parse
// only the single-item, full-DMG feed produced and validated by appcast.sh.
export function feed(bytes,key=publicKey) {
  requireValid(bytes.length <= 1024*1024,'Oversized Sparkle feed')
  const footer = bytes.indexOf('<!-- sparkle-signatures:')
  const match = footer>=0 && decode(bytes.subarray(footer)).match(/^<!-- sparkle-signatures:\nedSignature: ([A-Za-z0-9+/=]+)\nlength: (\d+)\n-->\n?$/)
  const signed = bytes.subarray(0,footer)
  requireValid(match && Number(match[2])===footer && verify(null,signed,key,signature(match[1])),'Invalid signed Sparkle feed')
  const xml = decode(signed)
  requireValid(!xml.includes('<!DOCTYPE') && !xml.includes('<!ENTITY') && (xml.match(/<item\b/g)??[]).length===1
    && xml.includes('xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"'),'Unexpected feed format')
  function one(source,re) {
    const matches = [...source.matchAll(re)]
    requireValid(matches.length===1,'Missing or ambiguous Sparkle field')
    return matches[0][1]
  }
  const value = name => one(xml,new RegExp('<sparkle:'+name+'>([^<]+)</sparkle:'+name+'>','g'))
  const enclosure = one(xml,/<enclosure\s+([^>]+)>/g)
  const attribute = name => one(enclosure,new RegExp('(?:^|\\s)'+name+'="([^"]+)"','g'))
  const v=version(value('shortVersionString')), build=Number(value('version')), size=Number(attribute('length'))
  requireValid(value('shortVersionString')===v && positive(build) && positive(size) && size<=maxDMG
    && value('hardwareRequirements')==='arm64','Invalid Sparkle release')
  return {version:v,build,size,url:attribute('url'),notes:value('fullReleaseNotesLink'),
    system:value('minimumSystemVersion'),signature:signature(attribute('sparkle:edSignature'))}
}

export function verifyDMG(info,dmg,key=publicKey) {
  requireValid(dmg.length===info.size && verify(null,dmg,key,info.signature),'Invalid Sparkle DMG signature')
}
export function verifyPair(m,info) {
  requireValid(info.version===m.version && info.build===m.build && info.size===m.sizeBytes && info.url===m.downloadURL
    && info.notes===m.releaseNotesURL && info.system===m.minimumSystemVersion,'Signed feed and release record disagree')
}
export function bundle(directory,tag,key=publicKey,channel='production') {
  function load(filename,max) {
    const path = join(directory,filename), stat = lstatSync(path)
    requireValid(stat.isFile() && stat.size>0 && stat.size<=max,'Unexpected release input')
    return readFileSync(path)
  }
  const record=load('release.json',65536), m=metadata(record,channel,tag)
  requireValid(version(tag)===m.version && readdirSync(directory).length===4,'Expected one matching release bundle')
  const xml=load('appcast.xml',1024*1024), info=feed(xml,key)
  verifyPair(m,info)
  const dmg=load(m.filename,maxDMG), sums=load('SHA256SUMS.txt',1024)
  requireValid(sha(dmg)===m.sha256 && decode(sums)===m.sha256+'  '+m.filename+'\n','Checksum mismatch')
  verifyDMG(info,dmg,key)
  return {tag,m,record,xml,dmg,sums}
}
