import { existsSync, lstatSync, readFileSync, readdirSync } from 'node:fs'
import { join } from 'node:path'
import { fileURLToPath } from 'node:url'
import { requireValid, version } from './artifacts.mjs'

const distribution=fileURLToPath(new URL('../../../distribution/',import.meta.url))
const sections={
  added:['Added','新增'], improved:['Improved','改进'], fixed:['Fixed','修复'], upgrade:['Upgrade','升级说明']
}
const exact=(object,keys)=>object && typeof object==='object' && !Array.isArray(object)
  && keys.length===Object.keys(object).length && keys.every(k=>Object.hasOwn(object,k))

function read(path,limit) {
  const stat=lstatSync(path)
  requireValid(stat.isFile() && stat.size<=limit,'Expected a bounded release notes file: '+path)
  const text=new TextDecoder('utf8',{fatal:true}).decode(readFileSync(path))
  // JSON.parse silently drops repeated keys. Count key tokens separately,
  // skipping complete string values (including escaped quotes).
  const fields=[...text.matchAll(/"(?:[^"\\]|\\.)*"\s*(:)?/g)].filter(m=>m[1]).length
  let parsed=0
  const data=JSON.parse(text,(_,value)=>{
    if (value && typeof value==='object' && !Array.isArray(value)) parsed+=Object.keys(value).length
    return value
  })
  requireValid(parsed===fields,'Duplicate key in '+path)
  return data
}

function validate(row,preview) {
  const fields=['version','en','zh']
  const archived=!preview && exact(row,[...fields,'tag','commit','publishedAt'])
  requireValid(archived || exact(row,fields),'Expected bilingual copy without publication facts or a complete historical record')
  const v=version(row.version)
  requireValid(v===row.version,'Use an unprefixed version in release notes')
  if (archived) {
    const {tag,commit,publishedAt}=row
    requireValid(version(tag)===v && typeof commit==='string' && /^[0-9a-f]{40}$/.test(commit)
      && typeof publishedAt==='string' && Number.isFinite(Date.parse(publishedAt))
      && new Date(publishedAt).toISOString().replace('.000Z','Z')===publishedAt,'Invalid historical release facts for '+v)
  }
  for (const locale of ['en','zh']) {
    const copy=row[locale]
    requireValid(exact(copy,Object.keys(sections)),'Missing or unknown section in '+v+' '+locale)
    let total=0
    for (const key of Object.keys(sections)) {
      const items=copy[key]
      requireValid(Array.isArray(items) && items.every(line=>typeof line==='string' && line.trim() && line.length<2000
        && !/[<>\u0000-\u001f\u007f\u2028\u2029]/u.test(line)),'Invalid note in '+v+' '+locale+' '+key)
      requireValid(items.length===row.en[key].length,'Missing translation in '+v+' '+key)
      total+=items.length
    }
    requireValid(total && (!preview || copy.upgrade.length),'Empty copy or missing preview upgrade instructions for '+v)
  }
}

// Both channels use reviewed, plain-text copy from the tag checkout. Never
// accept release destinations or decide whether a version is live from copy.
function render(row,preview) {
  const blocks=[]
  for (const [index,copy] of (preview ? [row.en,row.zh] : [row.en]).entries()) {
    blocks.push('## Aides '+row.version+(index===0?' release notes':' 更新日志'))
    for (const [key,labels] of Object.entries(sections)) {
      if (copy[key].length) {
        blocks.push('### '+labels[index])
        blocks.push(copy[key].map(line=>'- '+line.trim().replace(/[\\`*_~[\]@#|]/g,'\\$&')).join('\n'))
      }
    }
  }
  if (preview) blocks.push('https://aides.dev/changelog/'+row.version+' · https://aides.dev/zh/changelog/'+row.version)
  const body=blocks.join('\n\n')
  requireValid(Buffer.byteLength(body)<=60*1024,'Oversized GitHub release body for '+row.version)
  return body
}

export function catalog(root=distribution) {
  requireValid(lstatSync(root).isDirectory(),'Invalid distribution directory')
  const rows=read(join(root,'notes.json'),256*1024)
  requireValid(Array.isArray(rows) && rows.length,'Missing release history')
  const copies=new Map()
  function add(row,filename) {
    const preview=filename!==undefined
    validate(row,preview)
    requireValid(!preview || filename===row.version+'.json','Mismatched preview filename')
    requireValid(!copies.has(row.version),'Duplicate release notes for '+row.version)
    copies.set(row.version,{channel:preview?'production':'github',body:render(row,preview),tag:row.tag,commit:row.commit})
  }
  for (const row of rows) add(row)
  const previews=join(root,'upcoming')
  if (existsSync(previews)) {
    requireValid(lstatSync(previews).isDirectory(),'Invalid preview directory')
    for (const name of readdirSync(previews)) add(read(join(previews,name),32*1024),name)
  }
  return copies
}

export function releaseBody(tag,channel,{root=distribution,commit}={}) {
  const v=version(tag), item=catalog(root).get(v)
  requireValid(item && item.channel===channel,'Missing approved '+channel+' release copy for '+v)
  // A local preview can render historical copy. A workflow cannot reuse
  // historical facts for a different tag or a new source revision.
  if (commit!==undefined && item.tag) {
    requireValid(tag===item.tag && commit===item.commit,'Release conflicts with archived facts for '+v)
  }
  return item.body
}

if (import.meta.main) {
  const [tag,channel]=process.argv.slice(2)
  if (process.argv.length===2) catalog()
  else {
    requireValid(process.argv.length===4,'Usage: node scripts/macos/deliver/notes.mjs [TAG github|production]')
    console.log(releaseBody(tag,channel))
  }
}
