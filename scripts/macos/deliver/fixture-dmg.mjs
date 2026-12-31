import { spawn } from 'node:child_process'
import { mkdtempSync } from 'node:fs'
import { join } from 'node:path'

const creator = join(import.meta.dirname, '..', 'create-dmg.sh')

// Only for disposable Sparkle fixtures. Each attempt gets a fresh path.
// hdiutil can wait indefinitely for its helper even after SIGTERM.
export async function fixtureDMG(dir, image, version, { timeoutMs = 60000, legacyUDZO = false } = {}) {
  for (let attempt = 1; attempt <= 2; attempt++) {
    const dist = mkdtempSync(join(dir, 'dist-'))
    const file = join(dist, 'Aides-' + version + '-arm64.dmg')
    const completed = await new Promise((resolve, reject) => {
      const [command, ...args] = legacyUDZO
        ? ['hdiutil', 'create', '-volname', 'Aides', '-srcfolder', image, '-format', 'UDZO', '-size', '32768k', file]
        : ['/bin/bash', creator, image, file]
      const child = spawn(command, args, { detached: true, stdio: ['ignore', 'ignore', 'inherit'] })
      let timedOut = false
      const timer = setTimeout(() => {
        timedOut = true
        // The detached process group contains only this fixture's creator and its helpers.
        try { process.kill(-child.pid, 'SIGKILL') } catch (error) {
          if (error.code !== 'ESRCH') reject(error)
        }
      }, timeoutMs)
      child.once('error', error => { clearTimeout(timer); reject(error) })
      child.once('exit', (code, signal) => {
        clearTimeout(timer)
        if (timedOut) resolve(false)
        else if (code === 0) resolve(true)
        else reject(new Error('Test DMG creation failed: ' + (signal ?? code)))
      })
    })
    if (completed) return { dist, file }
    console.warn('Timed out creating Sparkle fixture', version, 'attempt', attempt)
  }
  throw new Error('Sparkle fixture creation timed out twice for ' + version)
}
